import AppKit

/// Deleting items for good, skipping the Trash: Delete Immediately (⌥⌘⌫), and items headed for the Trash on a disk
/// where it is unavailable. What may go is decided first (`plan`), then asked about, then deleted.
enum Deletion {
    nonisolated enum Source {
        case selection([URL])
        case noTrash(FileOps.NoTrash)

        var urls: [URL] {
            switch self {
            case .selection(let urls): FileOps.outermost(urls)
            case .noTrash(let failure): failure.urls
            }
        }
    }

    /// The original tab and selection must still own the decision after planning and again on approval.
    @discardableResult
    static func confirm(_ source: Source, in window: NSWindow?, files: FileCommands,
                        canAsk: @escaping () -> Bool, present: @escaping BrowserWindows.Alert,
                        then done: @escaping () -> Void) -> Task<Void, Never> {
        let asked = window != nil
        return Task { [weak window] in
            guard !Task.isCancelled else { return }
            let decided = await plan(source, copies: files.copies)
            guard canAsk() else { return }
            // The window to ask in closed while the plan was read: nothing changes.
            guard !Task.isCancelled, !asked || FileAlerts.canStillAsk(in: window) else { return }
            ask(decided, for: source, in: window, files: files, canAsk: canAsk, present: present, then: done)
        }
    }

    /// A Trash command still owns the question while its files are being checked.
    static func finishPlanning(_ confirming: Task<Void, Never>?) async {
        guard let confirming else { return }
        await withTaskCancellationHandler {
            await confirming.value
        } onCancel: { confirming.cancel() }
    }

    private static func ask(_ plan: Plan, for source: Source, in window: NSWindow?, files: FileCommands,
                            canAsk: @escaping () -> Bool, present: @escaping BrowserWindows.Alert, then done: @escaping () -> Void) {
        guard let first = plan.candidates.first else {
            if let alert = refusal(for: plan) { present(alert, window) { _ in } }
            return
        }
        let candidates = plan.candidates, chosen = plan.choices
        let alert = confirmation(for: source, first: first, candidates: candidates, refused: plan.refused)
        let hadWindow = window != nil
        var decision: ((NSApplication.ModalResponse) -> Void)? = { [weak window] response in
            guard response == .alertFirstButtonReturn, canAsk() else { return }
            guard !hadWindow || FileAlerts.canStillAsk(in: window) else { return }
            Task { [weak window] in
                let failures = await deleteAll(chosen)
                files.deletionFinished(at: candidates)
                if candidates.contains(where: Trash.isInTrash) { NotificationCenter.default.post(name: .trashChanged, object: nil) }
                done()
                if !failures.isEmpty, !hadWindow || FileAlerts.canStillAsk(in: window) {
                    present(FileAlerts.failureAlert(failures, .delete), window) { _ in }
                }
            }
        }
        present(alert, window) { response in
            let reply = decision
            decision = nil
            reply?(response)
        }
    }

    private static func refusal(for plan: Plan) -> NSAlert? {
        if let failure = plan.failure { return NSAlert(error: failure) }
        let refused = plan.refused
        guard let item = refused.first else { return nil }
        let alert = NSAlert()
        if refused.count == 1, let refusal = plan.readOnlyRefusal {
            alert.messageText = refusal.localizedDescription
            alert.informativeText = refusal.recoverySuggestion ?? ""
            return alert
        }
        alert.messageText = refused.count == 1 ? String(localized: "“\(item.lastPathComponent)” can’t be deleted.")
                                               : String(localized: "These \(refused.count) items can’t be deleted.", comment: "plural")
        alert.informativeText = String(localized: "Disks, and items in folders you don’t have permission to change, can’t be deleted here.")
        return alert
    }

    private static func confirmation(for source: Source, first: URL, candidates: [URL], refused: [URL]) -> NSAlert {
        let alert = NSAlert()
        if case .noTrash(let failure) = source {
            alert.messageText = candidates.count == 1 ? String(localized: "“\(first.lastPathComponent)” will be deleted immediately.")
                                                      : String(localized: "These \(candidates.count) items will be deleted immediately.", comment: "plural")
            if failure.reason == .denied {
                alert.informativeText = failure.localizedDescription + " " + String(localized: "You can’t undo this action.")
            } else {
                alert.informativeText = candidates.count == 1 ? String(localized: "Its disk has no Trash. You can’t undo this action.")
                                                              : String(localized: "Their disk has no Trash. You can’t undo this action.")
            }
        } else {
            alert.messageText = candidates.count == 1 ? String(localized: "Delete “\(first.lastPathComponent)” immediately?")
                                                      : String(localized: "Delete these \(candidates.count) items immediately?", comment: "plural")
            alert.informativeText = String(localized: "You can’t undo this action.")
        }
        if !refused.isEmpty {
            alert.informativeText += " " + String(localized: "\(refused.count) items can’t be deleted and will stay.", comment: "plural")
        }
        alert.alertStyle = .critical
        alert.addButton(withTitle: String(localized: "Delete", comment: "Alert button: delete the items for good, skipping the Trash"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.buttons[0].hasDestructiveAction = true
        alert.buttons[0].keyEquivalent = ""
        alert.buttons[1].keyEquivalent = "\r"
        return alert
    }

    /// What deleting `urls` for good deletes, and what it refuses. Disks, Trashes, and items in folders you can't change
    /// are refused up front: deleting one would remove its contents before failing on the item itself. Items inside
    /// other selected items are left to their parent.
    nonisolated struct Plan {
        let candidates: [URL]
        let refused: [URL]
        let choices: [Request]
        let readOnlyRefusal: RemovalVolume.Refusal?
        let failure: Error?

        init(choices: [Request], refused: [URL], readOnlyRefusal: RemovalVolume.Refusal?, failure: Error? = nil) {
            self.choices = choices
            candidates = choices.map(\.url)
            self.refused = refused
            self.readOnlyRefusal = readOnlyRefusal
            self.failure = failure
        }
    }

    nonisolated static func plan(_ urls: [URL], copies: CopyProviders,
                                volume: @escaping RemovalVolume.Reader = RemovalVolume.read) async -> Plan {
        await plan(.selection(urls), copies: copies, volume: volume)
    }

    nonisolated static func plan(_ source: Source, copies: CopyProviders,
                                volume: @escaping RemovalVolume.Reader = RemovalVolume.read) async -> Plan {
        await OwnThread.run {
            var refused: [URL] = []
            var readOnlyRefusal: RemovalVolume.Refusal?
            let candidates = source.urls.filter { url in
                // A Trash is emptied, never deleted itself.
                let fixed = FileOps.isWholeDisk(url) || Trash.isTrash(anySpelling: url)
                // An archive opened as a folder isn't changed either.
                let readOnly = RemovalVolume.refusal(in: [url], read: volume)
                if readOnlyRefusal == nil { readOnlyRefusal = readOnly }
                let changeable = readOnly == nil && access(url.deletingLastPathComponent().path, W_OK) == 0
                    && !ReadOnlyCopies.contains(url, copies: copies)
                if fixed || !changeable { refused.append(url) }
                return !fixed && changeable
            }
            switch source {
            case .selection:
                return Plan(choices: candidates.map(Request.init), refused: refused, readOnlyRefusal: readOnlyRefusal)
            case .noTrash(let failed):
                // A failed Trash is already an outermost selection. A replacement invalidates the entire offer.
                do {
                    if let readOnlyRefusal { throw readOnlyRefusal }
                    guard refused.isEmpty else { throw FileIdentity.Mismatch() }
                    let choices = try failed.items.compactMap { original -> Request? in
                        let item = try original.reopen()
                        guard Trash.canDelete(item) else { refused.append(item.url); return nil }
                        return Request(item)
                    }
                    return Plan(choices: choices, refused: refused, readOnlyRefusal: nil)
                } catch {
                    return Plan(choices: [], refused: failed.urls, readOnlyRefusal: readOnlyRefusal, failure: error)
                }
            }
        }
    }

    nonisolated struct Request: Sendable {
        let url: URL
        let chosen: Result<ChosenFile, Error>

        init(_ url: URL) {
            self.url = url
            chosen = Result { try ChosenFile(url) }
        }

        init(_ file: ChosenFile) {
            url = file.url
            chosen = .success(file)
        }
    }

    @concurrent
    static func deleteAll(_ choices: [Request]) async -> [(url: URL, error: Error)] {
        var failures: [(url: URL, error: Error)] = []
        for choice in choices {
            do { try choice.chosen.get().remove() } catch { failures.append((choice.url, error)) }
        }
        return failures
    }
}
