import AppKit

/// Deleting items for good, skipping the Trash: Delete Immediately (⌥⌘⌫), and items headed for the Trash on a disk
/// where it is unavailable. What may go is decided first (`plan`), then asked about, then deleted.
enum Deletion {
    /// Asks, then deletes `urls` for good (see `plan`): everything it may delete is tried, and whatever couldn't
    /// be deleted is listed. `noTrash` keeps the failed move's selection. `canAsk` says, once
    /// the plan is read, whether the original tab and selection still own the decision. It is checked again on approval.
    @discardableResult
    static func confirm(_ urls: [URL], in window: NSWindow?, noTrash: FileOps.NoTrash? = nil, files: FileCommands,
                        canAsk: @escaping () -> Bool, present: @escaping BrowserWindows.Alert,
                        then done: @escaping () -> Void) -> Task<Void, Never> {
        let asked = window != nil
        return Task { [weak window] in
            let decided = await plan(urls, copies: files.copies, denied: noTrash?.denied ?? [:])
            guard canAsk() else { return }
            // The window to ask in closed while the plan was read: nothing changes.
            guard !asked || FileAlerts.canStillAsk(in: window) else { return }
            ask(decided, in: window, noTrash: noTrash, files: files, canAsk: canAsk, present: present, then: done)
        }
    }

    private static func ask(_ plan: Plan, in window: NSWindow?, noTrash: FileOps.NoTrash?, files: FileCommands,
                            canAsk: @escaping () -> Bool, present: BrowserWindows.Alert, then done: @escaping () -> Void) {
        let (candidates, refused) = (plan.candidates, plan.refused)
        guard let first = candidates.first else {
            if let item = refused.first {
                let alert = NSAlert()
                if refused.count == 1, let refusal = plan.readOnlyRefusal {
                    alert.messageText = refusal.localizedDescription
                    alert.informativeText = refusal.recoverySuggestion ?? ""
                    present(alert, window) { _ in }
                    return
                }
                alert.messageText = refused.count == 1 ? String(localized: "“\(item.lastPathComponent)” can’t be deleted.")
                                                       : String(localized: "These \(refused.count) items can’t be deleted.", comment: "plural")
                alert.informativeText = String(localized: "Disks, and items in folders you don’t have permission to change, can’t be deleted here.")
                present(alert, window) { _ in }
            }
            return
        }
        let chosen = plan.choices
        let alert = NSAlert()
        if let noTrash {
            alert.messageText = candidates.count == 1 ? String(localized: "“\(first.lastPathComponent)” will be deleted immediately.")
                                                      : String(localized: "These \(candidates.count) items will be deleted immediately.", comment: "plural")
            if !noTrash.denied.isEmpty {
                alert.informativeText = noTrash.localizedDescription + " " + String(localized: "You can’t undo this action.")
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
        let hadWindow = window != nil
        present(alert, window) { [weak window] response in
            guard response == .alertFirstButtonReturn, canAsk() else { return }
            guard !hadWindow || FileAlerts.canStillAsk(in: window) else { return }
            Task { [weak window] in
                let failures = await deleteAll(chosen)
                files.deletionFinished(at: candidates)
                if candidates.contains(where: Trash.isInTrash) { NotificationCenter.default.post(name: .trashChanged, object: nil) }
                done()
                if !failures.isEmpty, !hadWindow || FileAlerts.canStillAsk(in: window) {
                    FileAlerts.report(failures, .delete, in: window)
                }
            }
        }
    }

    /// What deleting `urls` for good deletes, and what it refuses. Disks, Trashes, and items in folders you can't change
    /// are refused up front: deleting one would remove its contents before failing on the item itself. Items inside
    /// other selected items are left to their parent.
    struct Plan {
        let candidates: [URL]
        let refused: [URL]
        let choices: [Request]
        let readOnlyRefusal: RemovalVolume.Refusal?
    }

    nonisolated static func plan(_ urls: [URL], copies: CopyProviders, denied: [FilePathKey: ChosenFile.Snapshot] = [:],
                                volume: @escaping RemovalVolume.Reader = RemovalVolume.read) async -> Plan {
        await OwnThread.run {
            var refused: [URL] = []
            var readOnlyRefusal: RemovalVolume.Refusal?
            let candidates = FileOps.outermost(urls).filter { url in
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
            let choices = candidates.compactMap { url -> Request? in
                guard let original = denied[FilePathKey(url)] else { return Request(url) }
                guard let item = try? original.reopen(), Trash.canDelete(item) else { refused.append(url); return nil }
                return Request(item)
            }
            return Plan(candidates: choices.map(\.url), refused: refused, choices: choices, readOnlyRefusal: readOnlyRefusal)
        }
    }

    nonisolated struct Request: Sendable {
        let url: URL
        let chosen: Result<ChosenFile, Error>

        init(_ item: ChosenFile) {
            url = item.url
            chosen = .success(item)
        }

        init(_ url: URL) {
            self.url = url
            chosen = Result { try ChosenFile(url) }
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
