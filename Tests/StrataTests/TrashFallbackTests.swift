import AppKit
import Testing
@testable import Strata
@testable import StrataFiles
@testable import StrataModel
@testable import StrataQueue

@MainActor struct TrashFallbackTests {
    private let bin = ".Trashes/\(getuid())"

    private func denied(_ items: [URL], on root: URL, files: FileCommands, undo: UndoManager? = nil,
                        move: @escaping @Sendable (URL) throws -> URL? = { _ in throw CocoaError(.fileWriteNoPermission) })
        async throws -> FileOps.NoTrash {
        do {
            try await FileOps.trashInBackground(items, undo: undo, copies: files.copies, history: files.history,
                                                volume: { _ in .localMacFUSE(root) }, move: move)
        } catch let pending as FileOps.NoTrash {
            return pending
        }
        throw CocoaError(.fileWriteUnknown)
    }

    @Test func deniedTrashRequiresExplicitApprovalAndKeepsTheWholeSelection() async throws {
        let tree = try TestTree(bin + "/", "thé.txt", "thé.txt.bak", "other/thé.txt", "a/b", "ab", "link -> ab")
        let environment = try IndependentEnvironment()
        let files = environment.services.files
        try #require(chmod(tree.url(bin).path, 0o500) == 0)
        let before = tree.snapshot()
        let selected = ["thé.txt", "a", "link"].map(tree.url)
        let pending = try await denied(selected + [tree.url("a/b"), selected[0]], on: tree.root, files: files)
        #expect(pending.urls == selected && pending.denied.count == 3)
        var finished = false
        var question: NSAlert?
        var reply: ((NSApplication.ModalResponse) -> Void)?
        let show: BrowserWindows.Alert = { alert, _, answer in question = alert; reply = answer }
        await Deletion.confirm(pending.urls, in: nil, noTrash: pending, files: files, canAsk: { true },
                               present: show) { finished = true }.value
        let alert = try #require(question)
        try #require(alert.buttons.count == 2)
        #expect(alert.informativeText.contains(pending.localizedDescription))
        #expect(alert.buttons[0].hasDestructiveAction && alert.buttons[0].keyEquivalent.isEmpty)
        #expect(alert.buttons[1].keyEquivalent == "\r")
        let cancel = try #require(reply)
        cancel(.alertSecondButtonReturn)
        #expect(!finished && tree.snapshot() == before)
        reply = nil
        await Deletion.confirm(pending.urls, in: nil, noTrash: pending, files: files, canAsk: { true },
                               present: show) { finished = true }.value
        let approve = try #require(reply)
        approve(.alertFirstButtonReturn)
        for _ in 0..<1000 {
            if finished { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(finished && files.history.entries.isEmpty)
        #expect(tree.snapshot() == before.filter { !["thé.txt", "a/", "a/b", "link -> ab"].contains($0) })
    }

    @Test func sourcePermissionsAndUnrelatedErrorsNeverOfferDeletion() async throws {
        let tree = try TestTree(bin + "/", "chosen", "sibling")
        let environment = try IndependentEnvironment()
        let files = environment.services.files
        let root = tree.root, item = tree.url("chosen")
        let before = tree.snapshot()
        func expectFailure(_ volume: RemovalVolume, _ code: CocoaError.Code) async {
            do {
                try await FileOps.trashInBackground([item], undo: nil, copies: files.copies, history: files.history,
                                                    volume: { _ in volume }, move: { _ in throw CocoaError(code) })
                Issue.record("Expected the original Trash failure")
            } catch {
                #expect((error as? CocoaError)?.code == code)
            }
        }
        await expectFailure(.localMacFUSE(root), .fileWriteNoPermission)
        try #require(chmod(tree.url(bin).path, 0o500) == 0)
        await expectFailure(.writable, .fileWriteNoPermission)
        await expectFailure(.localMacFUSE(root), .fileWriteOutOfSpace)
        try #require(chflags(item.path, UInt32(UF_IMMUTABLE)) == 0)
        defer { chflags(item.path, 0) }
        await expectFailure(.localMacFUSE(root), .fileWriteNoPermission)
        #expect(files.history.entries.isEmpty && tree.snapshot() == before)
    }

    @Test func aReplacementCannotInheritTheFailedMoveBeforeOrAfterThePrompt() async throws {
        let tree = try TestTree(bin + "/", "folder/a", "folder/ab", "other/a")
        let environment = try IndependentEnvironment()
        let files = environment.services.files
        try #require(chmod(tree.url(bin).path, 0o500) == 0)
        let item = tree.url("folder/a")
        let pending = try await denied([item], on: tree.root, files: files)
        let early = await Deletion.plan([item], copies: files.copies, denied: pending.denied)
        try #require(early.candidates == [item])
        try FileManager.default.moveItem(at: tree.url("folder"), to: tree.url("saved"))
        try tree.add(["folder/"])
        try FileManager.default.linkItem(at: tree.url("saved/a"), to: item)
        let replaced = tree.snapshot()
        let late = await Deletion.plan([item], copies: files.copies, denied: pending.denied)
        #expect(late.refused == [item] && late.choices.isEmpty)
        #expect(await Deletion.deleteAll(early.choices).count == 1)
        #expect(tree.snapshot() == replaced)
    }

    @Test func onlyFailedItemsAreOfferedAndOnlySuccessfulMovesAreUndoable() async throws {
        let tree = try TestTree(bin + "/", "moved", "denied", "sibling")
        let environment = try IndependentEnvironment()
        let files = environment.services.files
        try #require(chmod(tree.url(bin).path, 0o500) == 0)
        let moved = tree.url("moved"), failed = tree.url("denied"), parked = tree.url("parked")
        let before = tree.snapshot()
        let undo = UndoManager()
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        let pending = try await denied([moved, failed], on: tree.root, files: files, undo: undo) { item in
            guard item == moved else { throw CocoaError(.fileWriteNoPermission) }
            try FileManager.default.moveItem(at: item, to: parked)
            return parked
        }
        undo.endUndoGrouping()
        #expect(pending.urls == [failed])
        #expect(files.history.entries.first?.moves.map(\.from) == [moved.path])
        #expect(tree.snapshot() == (before.filter { $0 != "moved" } + ["parked"]).sorted())
        try #require(undo.canUndo)
        undo.undo()
        await FileOps.undoWork?.value
        #expect(tree.snapshot() == before && tree.text("denied") == "denied")
    }
}
