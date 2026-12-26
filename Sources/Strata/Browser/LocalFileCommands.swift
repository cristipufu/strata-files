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
    let newFolderInside: NewFolderInside
    private var grouping: Grouping?

    private final class Grouping {
        var preparation: Task<Void, Never>?
    }

    init(context: any LocalFileCommandContext, files: FileCommands) {
        self.context = context
        self.files = files
        newFolderInside = NewFolderInside(context: context, files: files)
    }

    @discardableResult
    func newFolder(in directory: URL) -> URL? {
        create(in: directory, using: files.newFolder)
    }

    /// A column refresh can drop the old row and change the displayed path before a move or
    /// rename returns. Only an explicit change of selection or presentation ends that follow-up.
    func cancelGrouping(afterReload: Bool = false) {
        let previous = grouping
        if afterReload, previous?.preparation == nil { return }
        grouping = nil
        previous?.preparation?.cancel()
    }

    private func beginGrouping() -> Grouping {
        cancelGrouping()
        let request = Grouping()
        grouping = request
        return request
    }

    private func finishGrouping(_ request: Grouping?) -> (any LocalFileCommandContext)? {
        guard let request, grouping === request else { return nil }
        grouping = nil
        guard !Task.isCancelled, let context, context.isOnShow() else { return nil }
        return context
    }

    typealias PrepareGroup = @Sendable ([FileEntry], CopyProviders) async throws -> SiblingSelection

    func group(_ entries: [FileEntry], prepare: @escaping PrepareGroup = { try await SiblingSelection.prepare($0, copies: $1) },
               name: @escaping (SelectionFolder) -> Void) {
        guard let context, !entries.isEmpty, context.selectedURLs == entries.map(\.url) else { return }
        let request = beginGrouping()
        let decision = context.currentSelectionDecision(), undo = context.undoManager
        let work = Task { [weak self, weak request, files] in
            do {
                let selection = try await prepare(entries, files.copies)
                guard !Task.isCancelled, let request, self?.grouping === request, decision.isCurrent() else {
                    _ = self?.finishGrouping(request)
                    return
                }
                // The committed move owns its Undo even when the initiating pane closes.
                request.preparation = nil
                let folder = try await files.group(selection, undo: undo)
                if self?.finishGrouping(request) != nil { name(folder) }
            } catch {
                self?.finishGrouping(request)?.presentFileError(error)
            }
        }
        request.preparation = work
        context.commandWork = work
    }

    func name(_ folder: SelectionFolder, as name: String) {
        guard let context, context.isOnShow() else { return }
        let request = beginGrouping()
        context.commandWork = Task { [weak self, weak request] in
            do {
                let renamed = try await folder.name(name)
                self?.finishGrouping(request)?.selectWhenShown([renamed])
            } catch {
                self?.finishGrouping(request)?.presentFileError(error)
            }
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
    func transfer(_ urls: [URL], into target: URL, move: Bool, expected: TransferSelection? = nil) -> TransferJob? {
        guard let context, !urls.isEmpty else { return nil }
        let revision = context.navigationRevision
        // A tab can receive a drop while its view is outside the window's responder chain.
        let window = context.transferWindow
        let job = files.transfer(urls, into: target, move: move, expected: expected,
                                 undo: context.undoManager ?? window?.undoManager, conflicts: .sheet(for: window))
        selectWhenFinished(job, in: target, revision: revision)
        return job
    }

    private func selectWhenFinished(_ job: TransferJob, in target: URL?, revision: Int) {
        job.onFinish = { [weak context] job in
            guard let context, context.navigationRevision == revision else { return }
            Self.show(job.createdItems, in: target, of: context)
        }
    }

    private static func show(_ created: [URL], in target: URL?, of context: any LocalFileCommandContext) {
        let shown = target == nil || target?.lexicallyStandardized == context.targetDirectory?.lexicallyStandardized
        if shown, !created.isEmpty { context.selectWhenShown(created) }
        else { context.refresh() }
    }

    func makeAliases(of urls: [URL], in target: URL, expected: TransferSelection? = nil) {
        guard let context, !urls.isEmpty else { return }
        let revision = context.navigationRevision
        let undo = context.undoManager ?? context.transferWindow?.undoManager
        context.commandWork = Task { [weak context, files] in
            do {
                let made = try await files.makeAliases(of: urls, in: target, undo: undo, expected: expected)
                guard !Task.isCancelled, let context, context.navigationRevision == revision else { return }
                Self.show(made, in: target, of: context)
            } catch {
                guard !Task.isCancelled, !(error is CancellationError), let context, context.navigationRevision == revision else { return }
                context.presentFileError(error)
            }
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
                if !Task.isCancelled, let next, TrashedSelection.stillTrashed(context.selectedURLs, removed, listed: context.rowURLs) {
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
                    return Deletion.confirm(.noTrash(noTrash), in: window, files: files,
                                            canAsk: { selection.matches(remaining: remaining) },
                                            present: present) { [weak context] in
                        guard let context, context.navigationRevision == revision else { return }
                        context.refresh()
                    }
                }()
                await Deletion.finishPlanning(confirming)
            } catch {
                guard let context, context.navigationRevision == revision else { return }
                if !Task.isCancelled, !(error is CancellationError) { context.presentFileError(error) }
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
