import AppKit

/// A server's files (see `RemoteCopies`): Strata's own commands change the server, then the folder is listed again.
/// New Folder, Rename, Delete (there's no Trash on a server, so it asks first), Paste and dropping files copy onto the
/// server; moving within a server renames there. Duplicate, Compress, tags and the like stay off.
final class ServerCommands {
    private weak var context: (any BrowserCommandContext)?
    private let preferences: Prefs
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

    func waitForListing(in folder: URL, after change: RemoteChangeScope) {
        awaitingListing[FilePathKey(folder), default: []].append(change)
    }

    func listingApplied(in folder: URL) {
        guard !awaitingListing.isEmpty, let context, !context.services.remote.files.needsReload([folder]) else { return }
        awaitingListing[FilePathKey(folder)] = nil
    }

    func leaveFolder() { awaitingListing.removeAll() }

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

    static func serverDeletionTargets(_ urls: [URL], copies: RemoteCopyStore) -> [URL] {
        FileOps.outermost(urls).filter { copies.server(containing: $0) != nil && !isServerTop($0, copies: copies) }
    }

    private var serverName: String {
        guard let context else { return "" }
        return context.targetDirectory.flatMap { context.services.remote.copies.server(containing: $0)?.server.name } ?? ""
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

    /// Asks (a server has no Trash), then deletes for good.
    func delete(_ urls: [URL]) {
        guard let context else { return }
        let copies = context.services.remote.copies
        guard !urls.contains(where: { url in
            guard let (server, top) = copies.server(containing: url), server.browsesBuckets else { return false }
            return url.lexicallyStandardized == top || url.deletingLastPathComponent().lexicallyStandardized == top
        }) else { return Sounds.beep() }
        let urls = Self.serverDeletionTargets(urls, copies: copies)
        guard !urls.isEmpty, let window = context.commandWindow else { return Sounds.beep() }
        guard let (server, _) = copies.server(containing: urls[0]) else { return }
        let expected = Dictionary(urls.compactMap { copies.server(containing: $0).map { ($0.server.id, $0.server) } },
                                  uniquingKeysWith: { first, _ in first })
        let change = RemoteChange.delete(urls, expected: expected)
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
        let canDelete = context.currentSelectionDecision().isCurrent
        context.services.windows.sheet(alert, window) { [weak self] response in
            guard response == .alertFirstButtonReturn, canDelete() else { return }
            guard let self, let context = self.context else { return }
            let currentCopies = context.services.remote.copies
            guard urls.allSatisfy({ url in
                guard let (server, _) = currentCopies.server(containing: url) else { return false }
                return expected[server.id] == server
            }) else { return }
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
        let expected = copies.server(containing: folder)?.server
        if move, let expected, urls.allSatisfy({ copies.server(containing: $0)?.server.id == expected.id }) {
            let destination = Self.isServerTop(folder, copies: copies) ? "/" : folder.lastPathComponent
            return submit(.move(urls, into: folder, destination: destination), server: expected)
        }
        let canPresent = context.currentPresentation()
        context.commandWork = Task { [weak self, weak context] in
            do {
                let existing = try await files.names(in: folder, expected: expected)
                self?.askAndUpload(urls, into: folder, expected: expected, clashing: urls.map(\.lastPathComponent).filter(existing.contains))
            } catch is CancellationError {
                return
            } catch {
                guard let context, canPresent() else { return }
                Self.report(RemoteFiles.message(for: error), server: expected?.name ?? "", in: context)
                context.refresh()
            }
        }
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

    private func askAndUpload(_ urls: [URL], into folder: URL, expected: RemoteServer?, clashing: [String]) {
        guard let context else { return }
        let services = context.services
        if let expected, services.remote.copies.server(containing: folder)?.server != expected { return }
        let upload = { [weak context, services] (skipping: Set<String>) in
            if let expected, services.remote.copies.server(containing: folder)?.server != expected { return }
            let job = RemoteUploadJob(urls, into: folder, skipping: skipping, expected: expected,
                                      replacing: Set(clashing).subtracting(skipping), files: services.remote.files, copies: services.copies)
            job.onFinish = { job in
                guard let context else { return }
                if folder.lexicallyStandardized == context.targetDirectory?.lexicallyStandardized, !job.createdItems.isEmpty {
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
        let serverName = services.remote.copies.server(containing: folder)?.server.name ?? serverName
        let alert = NSAlert()
        alert.messageText = clashing.count == 1
            ? String(localized: "“\(clashing[0])” is already on “\(serverName)”", comment: "An item, then a server's name")
            : String(localized: "\(clashing.count) of these items are already on “\(serverName)”", comment: "plural; then a server's name")
        alert.informativeText = String(localized: "Replacing them can’t be undone; a folder is merged with the one that’s there.")
        alert.addButton(withTitle: String(localized: "Replace", comment: "Alert button: copy over what's on the server"))
        alert.addButton(withTitle: String(localized: "Skip", comment: "Alert button: leave what's on the server, copy the rest"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        services.windows.sheet(alert, window) { response in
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
        let preferences = context.preferences
        Task {
            guard let path = RemoteCopies.remotePath(of: await RealPath.of(folder), top: top),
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
            guard remote.servers.server(id: server.id) == server else { return }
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
