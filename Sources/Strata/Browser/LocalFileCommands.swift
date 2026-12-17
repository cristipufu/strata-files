import AppKit

@MainActor protocol LocalFileCommandContext: PaneCommandContext {
    var rowURLs: [URL] { get }
    var undoManager: UndoManager? { get }
    func presentFileError(_ error: Error)
}

/// Local file workflows keep their file owner through completion; their presentation belongs to one pane visit.
final class LocalFileCommands {
    private weak var context: (any LocalFileCommandContext)?
    private let files: FileCommands

    init(context: any LocalFileCommandContext, files: FileCommands) {
        self.context = context
        self.files = files
    }

    @discardableResult
    func newFolder(in directory: URL) -> URL? {
        create(in: directory, using: files.newFolder)
    }

    /// The folder is made where the pane isn't looking, so nothing is renamed or selected; the pane stays where it is.
    /// Nothing is made once `folder` is no longer the item chosen, such as a link put in its place.
    @discardableResult
    func newFolder(named name: String, inside folder: URL, expecting identity: FileIdentity) -> URL? {
        guard let context, FileIdentity.read(folder.path) == identity else { return nil }
        let revision = context.navigationRevision
        do {
            let url = try files.newFolder(in: folder, named: name, undo: context.undoManager)
            if context.navigationRevision == revision { context.refresh() }
            return url
        } catch {
            if context.navigationRevision == revision { context.presentFileError(error) }
            return nil
        }
    }

    @discardableResult
    func newFile(in directory: URL) -> URL? {
        create(in: directory, using: files.newFile)
    }

    private func create(in directory: URL, using make: (URL, UndoManager?) throws -> URL) -> URL? {
        guard let context else { return nil }
        let revision = context.navigationRevision
        do {
            let url = try make(directory, context.undoManager)
            guard context.navigationRevision == revision else { return url }
            context.renameWhenShown(url, in: directory)
            return url
        } catch {
            if context.navigationRevision == revision { context.presentFileError(error) }
            return nil
        }
    }

    @discardableResult
    func duplicate(_ urls: [URL]) -> TransferJob? {
        guard let context, !urls.isEmpty else { return nil }
        let revision = context.navigationRevision
        let job = files.duplicate(urls, undo: context.undoManager)
        selectWhenFinished(job, in: nil, revision: revision)
        return job
    }

    @discardableResult
    func transfer(_ urls: [URL], into target: URL, move: Bool) -> TransferJob? {
        guard let context, !urls.isEmpty else { return nil }
        let revision = context.navigationRevision
        let job = files.transfer(urls, into: target, move: move, undo: context.undoManager,
                                 conflicts: .sheet(for: context.transferWindow))
        selectWhenFinished(job, in: target, revision: revision)
        return job
    }

    private func selectWhenFinished(_ job: TransferJob, in target: URL?, revision: Int) {
        job.onFinish = { [weak context] job in
            guard let context, context.navigationRevision == revision else { return }
            let shown = target == nil || target?.lexicallyStandardized == context.targetDirectory?.lexicallyStandardized
            if shown, !job.createdItems.isEmpty { context.selectWhenShown(job.createdItems) }
            else { context.refresh() }
        }
    }

    /// Moves `urls` to the Trash (`moving` stands in for the move in tests); on a disk without one, offers Delete
    /// Immediately, but only while this pane is on show.
    @discardableResult
    func trash(_ urls: [URL], moving: (([URL], UndoManager?) async throws -> Void)? = nil) -> Task<Void, Never>? {
        guard let context, !urls.isEmpty else { return nil }
        let copies = files.copies
        guard urls.allSatisfy({ FileOps.canTrash(spelled: $0, copies: copies) }) else { Sounds.beep(); return nil }
        let removed = Set(urls.map(\.fileViewKey))
        let next = TrashedSelection.next(after: removed, in: context.rowURLs)
        let undo = context.undoManager, revision = context.navigationRevision
        let window = context.commandWindow, asked = window != nil
        let present = context.presentAlert, selection = context.currentSelectionDecision()
        let files = files
        let move = moving ?? { try await files.trash($0, undo: $1) }
        let work = Task { [weak context, weak window] in
            do {
                try await move(urls, undo)
                guard let context, context.navigationRevision == revision else { return }
                if let next, TrashedSelection.stillTrashed(context.selectedURLs, removed, listed: context.rowURLs) {
                    context.selectWhenShown([next])
                } else {
                    context.refresh()
                }
            } catch let noTrash as FileOps.NoTrash {
                let confirming: Task<Void, Never>? = {
                    guard let context, context.navigationRevision == revision,
                          !asked || FileAlerts.canStillAsk(in: window) else { return nil }
                    defer { context.refresh() }
                    let remaining = Set(noTrash.urls)
                    return Deletion.confirm(noTrash.urls, in: window, noTrash: true, files: files,
                                            canAsk: { selection.matches(remaining: remaining) },
                                            present: present) { [weak context] in
                        guard let context, context.navigationRevision == revision else { return }
                        context.refresh()
                    }
                }()
                await confirming?.value
            } catch {
                guard let context, context.navigationRevision == revision else { return }
                context.presentFileError(error)
                context.refresh()
            }
        }
        context.commandWork = work
        return work
    }
}

extension BrowserViewController: LocalFileCommandContext {
    var rowURLs: [URL] { rows.map(\.url) }
}
