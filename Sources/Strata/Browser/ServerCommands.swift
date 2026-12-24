import AppKit

/// A server's files (see `RemoteCopies`): Strata's own commands change the server, then the folder is listed again.
/// New Folder, Rename, Delete (there's no Trash on a server, so it asks first), Paste and dropping files copy onto the
/// server; moving within a server renames there. Duplicate, Compress, tags and the like stay off.
@MainActor final class ServerCommands {
    private weak var context: (any BrowserCommandContext)?
    private let preferences: Prefs
    private var deletionCheck: (id: UUID, task: Task<Void, Never>)?
    private var uploadChecks: [UUID: Task<Void, Never>] = [:]
    private var decisions: [UUID: (NSApplication.ModalResponse) -> Void] = [:]
    private var awaitingListing: [FilePathKey: [RemoteChangeScope]] = [:]

    /// Every affected pane retires its old selection. Only the originating visit may select a result.
    struct FolderChange {
        static let notification = Notification.Name("StrataServerFilesDidChange")
        let scope: RemoteChangeScope
        weak var origin: (any BrowserCommandContext)?

        func post(on queue: TransferQueue) {
            NotificationCenter.default.post(name: Self.notification, object: queue, userInfo: ["change": self])
        }

        static func received(_ note: Notification) -> Self? { note.userInfo?["change"] as? Self }
    }

    init(context: any BrowserCommandContext) {
        self.context = context
        preferences = context.preferences
    }

    isolated deinit {
        deletionCheck?.task.cancel()
        cancelUploads()
    }

    private func cancelUploads() {
        let checks = uploadChecks.values
        uploadChecks.removeAll()
        for check in checks { check.cancel() }
    }

    /// Keep a pending decision in the pane. The window only has a token, consumed even on dismissal.
    private func askOnce(_ alert: NSAlert, in window: NSWindow, answer: @escaping (NSApplication.ModalResponse) -> Void) {
        guard let context else { return }
        let id = UUID()
        decisions[id] = answer
        context.services.windows.sheet(alert, window) { [weak self] response in
            let answer = self?.decisions.removeValue(forKey: id)
            answer?(response)
        }
    }

    func waitForListing(in folder: URL, after change: RemoteChangeScope) {
        awaitingListing[FilePathKey(folder), default: []].append(change)
    }

    func listingApplied(in folder: URL) {
        guard !awaitingListing.isEmpty, let context, !context.services.remote.files.needsReload([folder]) else { return }
        awaitingListing[FilePathKey(folder)] = nil
    }

    func leaveFolder() {
        awaitingListing.removeAll()
        decisions.removeAll()
        cancelUploads()
    }

    private var pendingChanges: [RemoteChangeScope] {
        guard !awaitingListing.isEmpty, let folder = context?.targetDirectory else { return [] }
        return awaitingListing[FilePathKey(folder)] ?? []
    }

    func resumePendingRefresh() {
        if !pendingChanges.isEmpty { context?.refreshServerFolder() }
    }

    func canStart(_ change: RemoteChangeScope) -> Bool {
        guard let context, !context.services.remote.files.needsReload(change.targets) else { return false }
        if pendingChanges.contains(where: { $0.conflicts(with: change) }) { return false }
        return context.services.transfers.canStart(change)
    }

    /// Whether `url` is a server's own top folder (its `/`), which can't be renamed or deleted.
    static func isServerTop(_ url: URL, copies: RemoteCopyStore) -> Bool {
        guard let (_, top) = copies.server(containing: url) else { return false }
        return top.lexicallyStandardized == url.lexicallyStandardized
    }

    func newFolder(in folder: URL) {
        guard let server = context?.services.remote.copies.server(containing: folder)?.server else { return }
        submit(.newFolder(in: folder), server: server)
    }

    var newFileName: RemoteItemName { .file(extension: preferences.newFileExtension) }

    func newFile(in folder: URL) {
        guard let server = context?.services.remote.copies.server(containing: folder)?.server else { return }
        submit(.newFile(in: folder, name: newFileName), server: server)
    }

    func rename(_ url: URL, to name: String) {
        guard let copies = context?.services.remote.copies else { return }
        guard let (server, _) = copies.server(containing: url), !Self.isServerTop(url, copies: copies) else { return Sounds.beep() }
        submit(.rename(url, to: name), server: server)
    }

    var isCheckingDeletion: Bool { deletionCheck != nil }

    func cancelDeletionCheck() {
        guard let check = deletionCheck else { return }
        deletionCheck = nil
        check.task.cancel()
        context?.footerDidChange()
    }

    /// Planning belongs to this selection. Only after confirmation does the queue own a change.
    func delete(_ urls: [URL]) {
        guard !isCheckingDeletion, let first = urls.first, let context, let window = context.commandWindow else { return }
        let copies = context.services.remote.copies
        // Results have no target directory. The first item names the server that must own all the others.
        let origin = context.targetDirectory ?? first
        guard let server = copies.server(containing: origin)?.server else { return }
        let decision = context.currentSelectionDecision()
        if urls.count == 1 {
            return confirm(ServerDeletionPlan(urls, on: server, copies: copies), decision: decision, in: window)
        }
        guard canStart(.init(items: urls)) else { return }
        let id = UUID()
        let check = Task { [weak self, weak window] in
            let plan = await ServerDeletionPlan.batch(urls, on: server, copies: copies)
            guard let self, deletionCheck?.id == id else { return }
            deletionCheck = nil
            self.context?.footerDidChange()
            guard !Task.isCancelled, let window, !isCheckingDeletion else { return }
            confirm(plan, decision: decision, in: window)
        }
        deletionCheck = (id, check)
        context.commandWork = check
        context.footerDidChange()
    }

    private func confirm(_ plan: ServerDeletionPlan?, decision: PaneSelectionDecision, in window: NSWindow) {
        guard decision.isCurrent(), let context, context.commandWindow === window else { return }
        guard let plan else { return Sounds.beep() }
        let server = plan.server
        let registry = context.services.remote.servers.registry
        guard registry.server(id: server.id) == server else { return }
        let urls = plan.items.urls
        let change = RemoteChange.delete(plan.items, paths: plan.paths)
        guard canStart(change.scope) else { return }
        let serverName = server.name
        let alert = NSAlert()
        alert.messageText = urls.count == 1
            ? String(localized: "Delete “\(urls[0].lastPathComponent)” from “\(serverName)”?", comment: "An item, then a server's name")
            : String(localized: "Delete \(urls.count) items from “\(serverName)”?", comment: "plural; then a server's name")
        alert.informativeText = String(localized: "There’s no Trash on a server: this can’t be undone.")
        alert.alertStyle = .warning
        alert.addButton(withTitle: String(localized: "Delete", comment: "Alert button: delete for good"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.buttons[0].hasDestructiveAction = true
        askOnce(alert, in: window) { [weak self, weak window] response in
            guard response == .alertFirstButtonReturn, decision.isCurrent(), registry.server(id: server.id) == server,
                  let self, let window, self.context?.commandWindow === window else { return }
            self.submit(change, server: server)
        }
    }

    /// Copies `urls` onto the server's `folder`; `move` from the same server renames them there instead (nothing is
    /// downloaded). Anything else is copied: from this Mac, a container or another server (read in full first), and
    /// what's elsewhere stays. Names already on the server (asked of the server, not the copy) are asked about once:
    /// replace them, or skip them.
    func copy(_ urls: [URL], into folder: URL, move: Bool) {
        guard !urls.isEmpty, let context else { return }
        let copies = context.services.remote.copies
        let files = context.services.remote.files
        guard let expected = copies.server(containing: folder)?.server else { return }
        if move, urls.allSatisfy({ copies.server(containing: $0)?.server.id == expected.id }) {
            let destination = Self.isServerTop(folder, copies: copies) ? "/" : folder.lastPathComponent
            return submit(.move(urls, into: folder, destination: destination), server: expected)
        }
        let canPresent = context.currentPresentation()
        let selected = context.services.remote.uploadSelection
        let visit = context.navigationRevision
        let selection = context.selectionRevision
        let id = UUID()
        let check = Task { [weak self, weak context] in
            defer { self?.uploadChecks[id] = nil }
            do {
                try Task.checkCancellation()
                let clashing = try await files.clashes(for: urls, in: folder, expected: expected, selected: selected)
                try Task.checkCancellation()
                guard context?.navigationRevision == visit else { return }
                self?.askAndUpload(urls, into: folder, expected: expected, selected: selected, clashing: clashing,
                                   maySelect: { [weak context] in canPresent() && context?.selectionRevision == selection })
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, let context, canPresent() else { return }
                Self.report(RemoteFiles.message(for: error), server: expected.name, in: context)
                context.refresh()
            }
        }
        uploadChecks[id] = check
        context.commandWork = check
    }

    enum UploadChoice: Equatable {
        case upload(skipping: Set<String>)
        case ask
    }

    /// Whether to ask before copying into a server folder where `clashing` names are already taken. Replacing there
    /// can't be undone: with no window to ask in (it closed while the names were read), what's there stays and only
    /// the rest is copied.
    static func uploadChoice(clashing: [String], canAsk: Bool) -> UploadChoice {
        guard !clashing.isEmpty else { return .upload(skipping: []) }
        return canAsk ? .ask : .upload(skipping: Set(clashing))
    }

    private func askAndUpload(_ urls: [URL], into folder: URL, expected: RemoteServer, selected: RemoteUploadSelection,
                              clashing: [String], maySelect: @escaping () -> Bool) {
        guard let context else { return }
        let visit = context.navigationRevision
        guard context.services.remote.copies.server(containing: folder)?.server == expected else { return }
        let upload = { [weak context] (skipping: Set<String>) in
            guard let context, context.navigationRevision == visit else { return }
            let services = context.services
            guard services.remote.copies.server(containing: folder)?.server == expected else { return }
            let job = RemoteUploadJob(urls, into: folder, skipping: skipping, expected: expected,
                                      replacing: Set(clashing).subtracting(skipping), files: services.remote.files,
                                      copies: services.copies, selected: selected)
            job.onFinish = { [weak context] job in
                guard let context, context.navigationRevision == visit else { return }
                if maySelect(), folder.lexicallyStandardized == context.targetDirectory?.lexicallyStandardized, !job.createdItems.isEmpty {
                    context.selectWhenShown(job.createdItems)
                } else {
                    context.refresh()
                }
            }
            services.transfers.add(job)
        }
        let window = context.transferWindow
        if case .upload(let skipping) = Self.uploadChoice(clashing: clashing, canAsk: window != nil) { return upload(skipping) }
        guard let window else { return }
        let serverName = expected.name
        let alert = NSAlert()
        alert.messageText = clashing.count == 1
            ? String(localized: "“\(clashing[0])” is already on “\(serverName)”", comment: "An item, then a server's name")
            : String(localized: "\(clashing.count) of these items are already on “\(serverName)”", comment: "plural; then a server's name")
        alert.informativeText = String(localized: "Replacing them can’t be undone; a folder is merged with the one that’s there.")
        alert.addButton(withTitle: String(localized: "Replace", comment: "Alert button: copy over what's on the server"))
        alert.addButton(withTitle: String(localized: "Skip", comment: "Alert button: leave what's on the server, copy the rest"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        askOnce(alert, in: window) { [weak context, weak window] response in
            guard let window, context?.transferWindow === window else { return }
            switch response {
            case .alertFirstButtonReturn: upload([])
            case .alertSecondButtonReturn: upload(Set(clashing))
            default: break
            }
        }
    }

    /// Open in Terminal on an SFTP server: an ssh session (your terminal app) that starts in `folder`. Off for a
    /// bucket. True when the folder is a server's (opened, or refused with a beep).
    func openTerminal(in folder: URL?) -> Bool {
        guard let context, let folder, let (server, top) = context.services.remote.copies.server(containing: folder) else { return false }
        guard server.kind == .sftp else {
            Sounds.beep()
            return true
        }
        let preferences = context.preferences, copies = context.services.remote.copies
        Task {
            guard let path = copies.serverPath(of: await RealPath.of(folder), top: top),
                  copies.server(containing: folder)?.server == server,
                  await ProjectActions.openCommandFile(named: "\(server.name) — Terminal", body: server.terminalScript(path: path), preferences: preferences)
            else { return Sounds.beep() }
        }
        return true
    }

    private func submit(_ change: RemoteChange, server: RemoteServer) {
        guard let context, canStart(change.scope) else { return }
        let queue = context.services.transfers
        let remote = context.services.remote
        let job = RemoteChangeJob(change, server: server, files: remote.files)
        let canPresent = context.currentPresentation()
        let selection = context.selectionRevision
        job.onFinish = { [weak context] job in
            guard remote.servers.registry.server(id: server.id) == server else { return }
            let maySelect = context?.selectionRevision == selection
            if let scope = job.affectedScope {
                FolderChange(scope: scope, origin: canPresent() ? context : nil).post(on: queue)
            }
            guard let context, canPresent() else { return }
            if job.state == .failed {
                Self.report(job.statusText, server: server.name, in: context, refreshFailed: job.onlyRefreshFailed)
            }
            guard job.affectedScope != nil, canPresent() else { return }
            Self.apply(job, in: context, maySelect: maySelect)
        }
        guard queue.add(job) else { return }
        context.commandWork = Task { await job.finished() }
    }

    private static func apply(_ job: RemoteChangeJob, in context: any BrowserCommandContext, maySelect: Bool) {
        guard maySelect, job.state == .finished, let item = job.createdItems.first,
              let folder = context.targetDirectory, FilePathKey(item.deletingLastPathComponent()) == FilePathKey(folder)
        else { return context.refreshServerFolder() }
        switch job.kind {
        case .newFile, .newFolder: context.renameWhenShown(item, in: folder)
        case .rename, .move: context.selectWhenShown(job.createdItems)
        case .delete: context.refreshServerFolder()
        }
    }

    private static func report(_ message: String, server: String, in context: any BrowserCommandContext, refreshFailed: Bool = false) {
        guard let window = context.commandWindow, window.isVisible, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = refreshFailed ? String(localized: "Listing incomplete")
            : String(localized: "“\(server)” couldn’t make that change", comment: "A server's name")
        alert.informativeText = message
        context.presentAlert(alert, window) { _ in }
    }
}
