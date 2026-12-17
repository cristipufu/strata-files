import Foundation

/// One receipt for the initial grouping, its inline name, and both directions of native Undo.
/// Naming changes the paths on this receipt. Later, ordinary renames are independent operations.
package final class SelectionFolder {
    package nonisolated static let actionName = "New Folder with Selection"

    private let history: OperationLog
    private let copies: CopyProviders
    private let id: UUID
    private var group: GroupedItems
    private var isGrouped = true
    private var acceptsName = true
    private var naming: Task<URL, Error>?

    package var url: URL { group.folder.url }

    private init(_ group: GroupedItems, id: UUID, history: OperationLog, copies: CopyProviders) {
        self.group = group
        self.id = id
        self.history = history
        self.copies = copies
    }

    package static func make(_ selection: SiblingSelection, undo: UndoManager?, history: OperationLog,
                             copies: CopyProviders) async throws -> SelectionFolder {
        let (group, failure) = try await GroupedItems.make(selection, copies: copies)
        let entry = await group.historyEntry()
        let receipt = SelectionFolder(group, id: entry.id, history: history, copies: copies)
        history.record(entry)
        receipt.register(in: undo, undoing: true)
        if let failure { throw failure }
        return receipt
    }

    package func name(_ name: String) async throws -> URL {
        try Task.checkCancellation()
        guard acceptsName, history.canUpdateEntry(id) else { throw POSIXError(.ESTALE) }
        acceptsName = false
        let work = Task {
            try await history.whileChanging(id) {
                group = try await group.named(name, copies: copies)
                history.record(await group.historyEntry(), updating: id)
                return url
            }
        }
        naming = work
        defer { naming = nil }
        return try await withTaskCancellationHandler {
            try await work.value
        } onCancel: { work.cancel() }
    }

    /// History may have been reopened since the grouping. Its recorded identities must still match.
    static func undo(_ entry: OperationLog.Entry, history: OperationLog, copies: CopyProviders, undo: UndoManager?) async throws {
        let group = try await reopen(entry)
        let receipt = SelectionFolder(group, id: entry.id, history: history, copies: copies)
        defer { if !receipt.isGrouped { receipt.register(in: undo, undoing: false) } }
        try await receipt.reverse()
    }

    @concurrent private static func reopen(_ entry: OperationLog.Entry) async throws -> GroupedItems {
        try GroupedItems.recorded(entry)
    }

    private func register(in undo: UndoManager?, undoing: Bool) {
        FileOps.register(Self.actionName, undo) { [self] manager in
            acceptsName = false
            FileOps.afterUndoWork { [self] in
                _ = await naming?.result
                guard isGrouped == undoing else { return }
                do {
                    try await history.whileChanging(id) {
                        if undoing { try await reverse() }
                        else { try await redo() }
                    }
                } catch let error as POSIXError where [.ESTALE, .ENOENT, .ELOOP, .ENOTDIR, .EBUSY].contains(error.code) {
                    // A missing item, changed owner or concurrent History undo invalidated this step.
                } catch let error as CocoaError where error.code == .fileWriteFileExists {
                    // As with other move receipts, a new occupant keeps its place.
                } catch {
                    FileOps.reportUndoFailure(Self.actionName, error)
                }
            }
            register(in: manager, undoing: !undoing)
        }
    }

    private func reverse() async throws {
        let interrupted = try await group.undo(copies: copies)
        isGrouped = false
        if let interrupted {
            group = interrupted.returned
            await history.splitGroup(id, stillGrouped: interrupted.stillGrouped, undoing: true)
            throw interrupted.failure
        }
        history.setUndone(id, true)
    }

    private func redo() async throws {
        let (restored, failure) = try await GroupedItems.make(group.selection, copies: copies, reusing: group.folder)
        group = restored
        isGrouped = true
        if let failure {
            await history.splitGroup(id, stillGrouped: group, undoing: false)
            throw failure
        }
        history.updateContainerIdentities(id, [url.path: group.folder.historyIdentity ?? ""])
        history.setUndone(id, false)
    }
}
