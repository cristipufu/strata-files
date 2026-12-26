import Foundation

/// Executes local file commands with one owner for History, preferences, copy routing and transfers. AppKit keeps
/// selection, confirmation sheets and presentation; this layer receives the captured items and never rereads a view.
package final class FileCommands {
    /// Permanent deletions have no History entry. Their completion tells views of this environment which disks changed.
    package static let deletionDidFinishNotification = Notification.Name("StrataDeletionFinished")
    package static let deletionURLsKey = "deletionURLs"

    package func deletionFinished(at urls: [URL]) {
        NotificationCenter.default.post(name: Self.deletionDidFinishNotification, object: self, userInfo: [Self.deletionURLsKey: urls])
    }

    package let transfers: TransferQueue
    package var history: OperationLog { transfers.history }
    package var copies: CopyProviders { transfers.copies }

    package init(transfers: TransferQueue) { self.transfers = transfers }

    package func newFolder(in directory: URL, undo: UndoManager?) throws -> URL {
        try FileOps.newFolder(in: directory, undo: undo, copies: copies, history: history)
    }

    package func newFolder(named name: String, inside folder: ChosenFile, undo: UndoManager?) async throws -> URL {
        try await FileOps.newFolder(named: name, inside: folder, undo: undo, copies: copies, history: history)
    }

    package func group(_ selection: SiblingSelection, undo: UndoManager?) async throws -> SelectionFolder {
        try await SelectionFolder.make(selection, undo: undo, history: history, copies: copies)
    }

    package func newFile(in directory: URL, undo: UndoManager?) throws -> URL {
        try FileOps.newFile(in: directory, extension: transfers.preferences.newFileExtension, undo: undo,
                            copies: copies, history: history)
    }

    package func rename(_ url: URL, to name: String, undo: UndoManager?) async throws -> URL {
        try await FileOps.rename(url, to: name, undo: undo, copies: copies, history: history)
    }

    package func trash(_ urls: [URL], undo: UndoManager?) async throws {
        try await FileOps.trashInBackground(urls, undo: undo, copies: copies, history: history)
    }

    package func duplicate(_ urls: [URL], undo: UndoManager?) -> TransferJob {
        transfers.enqueue(moves: urls.map { TransferMove(from: $0, to: $0) }, mode: .copy,
                          undo: undo, conflicts: .keepBoth)
    }

    /// One History entry for all of them, also when only some could be made.
    @discardableResult
    package func makeAliases(of items: [URL], in folder: URL, undo: UndoManager?,
                             expected: TransferSelection? = nil) async throws -> [URL] {
        let (made, failure) = try await AliasMaker.make(of: items, in: folder, copies: copies, expected: expected)
        let urls = made.map(\.url), landed = LandedFiles()
        for alias in made { landed.set(alias.identity, at: alias.url) }
        TransferUndo.register(created: urls, moved: [], replaced: [], actionName: AliasMaker.actionName, undo: undo,
                              landed: landed, historyKeys: await landed.historyKeys(for: urls), queue: transfers)
        if let failure { throw failure }
        return urls
    }

    package func transfer(_ urls: [URL], into directory: URL, move: Bool, expected: TransferSelection?,
                          undo: UndoManager?, conflicts: ConflictResolver) -> TransferJob {
        transfers.enqueue(urls, to: directory, mode: move ? .move : .copy, undo: undo, conflicts: conflicts, expected: expected)
    }
}
