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
                                                volume: { _ in .mounted(root) }, move: move)
        } catch let pending as FileOps.NoTrash {
            return pending
        }
        throw CocoaError(.fileWriteUnknown)
    }

    @Test(arguments: [CocoaError.Code.fileReadNoPermission, .fileWriteNoPermission])
    func aStartupDiskPermissionErrorRemainsAPermissionError(_ code: CocoaError.Code) async throws {
        let tree = try TestTree("chosen", "chosen.txt", "other/chosen")
        let environment = try IndependentEnvironment()
        let files = environment.services.files
        let error = try await #require(throws: CocoaError.self) {
            try await FileOps.trashInBackground([tree.url("chosen")], undo: nil, copies: files.copies,
                                               history: files.history, volume: { _ in .writable }) { _ in
                throw CocoaError(code)
            }
        }
        #expect(error.code == code && files.history.entries.isEmpty)
        #expect(tree.snapshot() == ["chosen", "chosen.txt", "other/", "other/chosen"])
    }

    @Test(arguments: [false, true])
    func aReplacedTrashResultBelongsToNeitherUndoNorHistory(synchronous: Bool) async throws {
        let tree = try TestTree("chosen", "chosen.txt", "spare", "other/chosen")
        let environment = try IndependentEnvironment(), undo = UndoManager()
        let files = environment.services.files
        let item = tree.url("chosen"), parked = tree.url("parked"), saved = tree.url("saved"), spare = tree.url("spare")
        let move: @Sendable (URL) throws -> URL? = { source in
            try FileManager.default.moveItem(at: source, to: parked)
            try FileManager.default.moveItem(at: parked, to: saved)
            try FileManager.default.moveItem(at: spare, to: parked)
            return parked
        }
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        if synchronous {
            try FileOps.trash([item], undo: undo, copies: files.copies, history: files.history, move: move)
        } else {
            try await FileOps.trashInBackground([item], undo: undo, copies: files.copies, history: files.history, move: move)
        }
        undo.endUndoGrouping()
        let entry = try #require(files.history.entries.first)
        #expect(await !files.history.canUndo(entry))
        let reopened = OperationLog(storage: environment.storage, copies: files.copies)
        let savedEntry = try #require(reopened.entries.first)
        #expect(await !reopened.canUndo(savedEntry))
        if undo.canUndo {
            undo.undo()
            await FileOps.undoWork?.value
        }
        #expect(tree.text("parked") == "spare" && tree.text("saved") == "chosen")
        #expect(tree.snapshot() == ["chosen.txt", "other/", "other/chosen", "parked", "saved"])
    }

    @Test func aReplacedMemberInvalidatesTheEntireFallback() async throws {
        let tree = try TestTree("chosen", "chosen.txt", "spare", "other/chosen")
        let environment = try IndependentEnvironment()
        let files = environment.services.files
        let item = tree.url("chosen"), selected = [item, tree.url("chosen.txt")]
        let pending = try await denied(selected, on: tree.root, files: files)
        try FileManager.default.moveItem(at: item, to: tree.url("saved"))
        try FileManager.default.moveItem(at: tree.url("spare"), to: item)
        let plan = await Deletion.plan(.noTrash(pending), copies: files.copies)
        #expect(plan.candidates.isEmpty && plan.refused == selected)
        #expect(tree.text("chosen") == "spare" && tree.text("saved") == "chosen")
        #expect(tree.snapshot() == ["chosen", "chosen.txt", "other/", "other/chosen", "saved"])
    }

    @Test(arguments: [false, true])
    func aCancelledRequestCannotStartAnotherVolumeMove(mounted: Bool) async throws {
        let tree = try TestTree(bin + "/", "chosen", "chosen.txt", "other/chosen")
        let environment = try IndependentEnvironment()
        let files = environment.services.files
        let item = tree.url("chosen"), before = tree.snapshot(), root = tree.root
        let move = Task {
            try await FileOps.trashInBackground([item], undo: nil, copies: files.copies, history: files.history,
                                               volume: { _ in mounted ? .mounted(root) : .writable }) { _ in
                withUnsafeCurrentTask { $0?.cancel() }
                throw CocoaError(mounted ? .fileWriteNoPermission : .featureUnsupported)
            }
        }
        await #expect(throws: CancellationError.self) { try await move.value }
        #expect(files.history.entries.isEmpty && tree.snapshot() == before)
    }

    @Test func aLaterSelectionCannotBeReplacedDuringAnEarlierMove() async throws {
        let tree = try TestTree("first", "later", "later.txt", "spare", "other/later")
        let environment = try IndependentEnvironment()
        let files = environment.services.files
        let first = tree.url("first"), later = tree.url("later"), parked = tree.url("parked")
        let saved = tree.url("saved"), spare = tree.url("spare"), unexpected = tree.url("unexpected")
        await #expect(throws: FileIdentity.Mismatch.self) {
            try await FileOps.trashInBackground([first, later], undo: nil, copies: files.copies, history: files.history,
                                                volume: { _ in .writable }) { item in
                if item == first {
                    try FileManager.default.moveItem(at: later, to: saved)
                    try FileManager.default.moveItem(at: spare, to: later)
                }
                let destination = item == first ? parked : unexpected
                try FileManager.default.moveItem(at: item, to: destination)
                return destination
            }
        }
        let entry = try #require(files.history.entries.first)
        #expect(entry.moves.map(\.from) == [first.path])
        #expect(tree.text("later") == "spare" && tree.text("saved") == "later")
        try await files.history.undo(entry, undoManager: nil)
        #expect(tree.snapshot() == ["first", "later", "later.txt", "other/", "other/later", "saved"])
        #expect(tree.text("first") == "first" && tree.text("later") == "spare")
    }

    @Test func nativeFailureMovesToTheVolumesTrashWithoutReplacingAnythingAndUndoRestoresTheSelection() async throws {
        let tree = try TestTree(bin + "/a.txt", "a.txt", "ab.txt", "other/a.txt", "folder/child", "link -> ab.txt")
        let environment = try IndependentEnvironment()
        let files = environment.services.files
        let root = tree.root, before = tree.snapshot()
        let selected = ["a.txt", "other/a.txt", "folder", "link"].map(tree.url)
        let undo = UndoManager()
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        try await FileOps.trashInBackground(selected + [tree.url("folder/child"), selected[0]], undo: undo,
            copies: files.copies, history: files.history, volume: { _ in .mounted(root) }) { item in
                throw CocoaError(item.lastPathComponent == "link" ? .featureUnsupported : .fileWriteNoPermission)
            }
        undo.endUndoGrouping()
        let entry = try #require(files.history.entries.first)
        #expect(entry.moves.map(\.from) == selected.map(\.path))
        #expect(tree.text(bin + "/a.txt") == bin + "/a.txt")
        #expect(tree.text(bin + "/a 2.txt") == "a.txt")
        #expect(tree.text(bin + "/a 3.txt") == "other/a.txt")
        #expect(tree.snapshot().contains(bin + "/link -> ab.txt"))
        #expect(tree.text(bin + "/folder/child") == "folder/child")
        #expect(await files.history.canUndo(entry))
        try #require(undo.canUndo)
        undo.undo()
        await FileOps.undoWork?.value
        #expect(tree.snapshot() == before)
        #expect(tree.text("a.txt") == "a.txt" && tree.text("other/a.txt") == "other/a.txt")
    }

    @Test func aBriefDenialRetriesOnlyTheTrashOpenAndPreservesCollisions() async throws {
        let tree = try TestTree(bin + "/a.txt", "a.txt", "ab.txt")
        let path = tree.url(".Trashes").path, item = try ChosenFile(tree.url("a.txt"))
        var denied: Set<FilePathKey> = []
        try #require(chmod(path, 0o600) == 0)
        defer { chmod(path, 0o700) }
        let moved = try await Trash.move(item, on: tree.root, deniedRoots: &denied, pause: {
            try #require(chmod(path, 0o700) == 0)
        })
        #expect(moved?.path == tree.url(bin + "/a 2.txt").path && denied.isEmpty)
        #expect(tree.text(bin + "/a.txt") == bin + "/a.txt" && tree.text("ab.txt") == "ab.txt")
        #expect(FileIdentity.read(tree.url(bin + "/a 2.txt").path) == item.identity)
    }

    @Test func aPersistentDenialWaitsOnlyOnceForSiblings() async throws {
        let tree = try TestTree(bin + "/", "a", "ab")
        let path = tree.url(".Trashes").path, before = tree.snapshot()
        var denied: Set<FilePathKey> = []
        try #require(chmod(path, 0o600) == 0)
        defer { chmod(path, 0o700) }
        let first = try await Trash.move(ChosenFile(tree.url("a")), on: tree.root, deniedRoots: &denied, pause: {})
        let second = try await Trash.move(ChosenFile(tree.url("ab")), on: tree.root, deniedRoots: &denied, pause: {
            Issue.record("A persistent denial should not delay every item")
        })
        try #require(chmod(path, 0o700) == 0)
        #expect(first == nil && second == nil && tree.snapshot() == before)
    }

    @Test func aReplacementDuringTheRetryNeverMoves() async throws {
        let tree = try TestTree(bin + "/", "chosen", "replacement", "sibling")
        let path = tree.url(".Trashes").path, chosen = tree.url("chosen")
        let saved = tree.url("saved"), replacement = tree.url("replacement")
        var denied: Set<FilePathKey> = []
        try #require(chmod(path, 0o600) == 0)
        defer { chmod(path, 0o700) }
        do {
            _ = try await Trash.move(ChosenFile(chosen), on: tree.root, deniedRoots: &denied, pause: {
                try FileManager.default.moveItem(at: chosen, to: saved)
                try FileManager.default.moveItem(at: replacement, to: chosen)
                try #require(chmod(path, 0o700) == 0)
            })
            Issue.record("A replacement must not move")
        } catch let error as POSIXError {
            #expect(error.code == .ESTALE)
        }
        #expect(tree.text("chosen") == "replacement" && tree.text("saved") == "chosen" && tree.text("sibling") == "sibling")
    }

    @Test func aSharedTrashCannotReceiveTheSelectionOrAuthorizeDeletion() async throws {
        let tree = try TestTree(bin + "/keep", "chosen", "chosen.txt")
        let environment = try IndependentEnvironment()
        let folder = tree.url(bin)
        try #require(chmod(folder.path, 0o720) == 0)
        defer { chmod(folder.path, 0o700) }
        let before = tree.snapshot()
        await #expect(throws: FileIdentity.Mismatch.self) {
            _ = try await denied([tree.url("chosen")], on: tree.root, files: environment.services.files)
        }
        #expect(environment.services.files.history.entries.isEmpty && tree.snapshot() == before)
    }

    @Test func aSourceDenialDoesNotMakeAWritableTrashUnavailable() async throws {
        let tree = try TestTree(bin + "/keep", "chosen", "chosen.txt")
        let before = tree.snapshot()
        var denied: Set<FilePathKey> = []
        let item = try ChosenFile(tree.url("chosen"))
        let error = try await #require(throws: POSIXError.self) {
            _ = try await Trash.move(item, on: tree.root, deniedRoots: &denied, using: { _, _, _, _ in
                throw POSIXError(.EACCES)
            })
        }
        #expect(error.code == .EACCES)
        #expect(tree.snapshot() == before)
    }

    @Test(arguments: [false, true])
    func aCollisionCannotRedirectTheRetry(replaceTrash: Bool) async throws {
        let tree = try TestTree(bin + "/chosen", "source/keep", "source/chosen", "other/chosen")
        let kept = tree.url(bin + "/chosen")
        let item = try ChosenFile(tree.url("source/chosen"))
        let replacing = tree.url(replaceTrash ? bin : "source")
        let saved = tree.url("saved")
        var denied: Set<FilePathKey> = []
        let attempt: ExclusiveRename.Attempt = { parent, name, destination, target in
            if target == "chosen" {
                try FileManager.default.moveItem(at: replacing, to: saved)
                try FileManager.default.createDirectory(at: replacing, withIntermediateDirectories: false)
                throw POSIXError(.EEXIST)
            }
            try ExclusiveRename.native(parent, name, destination, target)
        }
        await #expect(throws: FileIdentity.Mismatch.self) {
            _ = try await Trash.move(item, on: tree.root, deniedRoots: &denied, using: attempt)
        }
        let prior = replaceTrash ? saved.appending(path: "chosen") : kept
        #expect(try String(contentsOf: prior, encoding: .utf8) == bin + "/chosen")
        #expect(tree.text(replaceTrash ? "source/chosen" : "saved/chosen") == "source/chosen")
        #expect(tree.text("other/chosen") == "other/chosen")
        #expect(!tree.snapshot().contains(where: { $0.hasSuffix("chosen 2") }))
    }

    @Test func aLinkedTrashNeverReceivesTheSelection() async throws {
        let tree = try TestTree("outside/\(getuid())/keep", ".Trashes -> outside", "chosen", "sibling")
        let environment = try IndependentEnvironment()
        let files = environment.services.files
        let before = tree.snapshot(), item = tree.url("chosen")
        await #expect(throws: POSIXError.self) {
            _ = try await denied([item], on: tree.root, files: files)
        }
        #expect(tree.snapshot() == before && files.history.entries.isEmpty)
    }

    @Test func aReplacementDuringTheNativeAttemptNeverMovesOrGetsOffered() async throws {
        let tree = try TestTree(bin + "/", "chosen", "replacement", "sibling")
        let environment = try IndependentEnvironment()
        let files = environment.services.files
        let root = tree.root, item = tree.url("chosen"), saved = tree.url("saved"), replacement = tree.url("replacement")
        do {
            try await FileOps.trashInBackground([item], undo: nil, copies: files.copies, history: files.history,
                                                 volume: { _ in .mounted(root) }) { url in
                try FileManager.default.moveItem(at: url, to: saved)
                try FileManager.default.moveItem(at: replacement, to: url)
                throw CocoaError(.fileWriteNoPermission)
            }
            Issue.record("A replacement must not move")
        } catch {
            #expect((error as? CocoaError)?.code == .fileWriteNoPermission)
        }
        #expect(files.history.entries.isEmpty && tree.text("chosen") == "replacement" && tree.text("saved") == "chosen")
    }

    @Test func mixedVolumesKeepNativeAndManualMovesTogetherAndOfferOnlyRemovableFailures() async throws {
        let tree = try TestTree(bin + "/", "native", "other/native", "other/manual", "other/failed", "other/locked")
        let environment = try IndependentEnvironment()
        let files = environment.services.files
        let root = tree.root, other = tree.url("other"), native = tree.url("native"), parked = tree.url("parked")
        let manual = tree.url("other/manual"), failed = tree.url("other/failed"), locked = tree.url("other/locked")
        try #require(chflags(locked.path, UInt32(UF_IMMUTABLE)) == 0)
        defer { chflags(locked.path, 0) }
        let before = tree.snapshot()
        do {
            try await FileOps.trashInBackground([locked, native, failed, manual], undo: nil, copies: files.copies,
                history: files.history, volume: { .mounted($0 == native || $0 == manual ? root : other) }) { item in
                guard item == native else { throw POSIXError(.EACCES) }
                try FileManager.default.moveItem(at: item, to: parked)
                return parked
            }
            Issue.record("Expected a single confirmation for the remaining selection")
        } catch let pending as FileOps.NoTrash {
            #expect(pending.urls == [locked, failed])
            let plan = await Deletion.plan(.noTrash(pending), copies: files.copies)
            #expect(plan.candidates == [failed] && plan.refused == [locked])
        }
        let entry = try #require(files.history.entries.first)
        #expect(entry.moves.map(\.to) == [parked.path, tree.url(bin + "/manual").path])
        try await files.history.undo(entry, undoManager: nil)
        #expect(tree.snapshot() == before)
    }

    @Test func deniedTrashRequiresExplicitApprovalAndKeepsTheWholeSelection() async throws {
        let tree = try TestTree(bin + "/", "thé.txt", "thé.txt.bak", "other/thé.txt", "a/b", "ab", "link -> ab")
        let environment = try IndependentEnvironment()
        let files = environment.services.files
        try #require(chmod(tree.url(bin).path, 0o500) == 0)
        let before = tree.snapshot()
        let selected = ["thé.txt", "a", "link"].map(tree.url)
        let pending = try await denied(selected + [tree.url("a/b"), selected[0]], on: tree.root, files: files)
        #expect(pending.urls == selected && pending.items.count == 3 && pending.reason == .denied)
        var finished = false
        var question: NSAlert?
        var reply: ((NSApplication.ModalResponse) -> Void)?
        let show: BrowserWindows.Alert = { alert, _, answer in question = alert; reply = answer }
        await Deletion.confirm(.noTrash(pending), in: nil, files: files, canAsk: { true },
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
        await Deletion.confirm(.noTrash(pending), in: nil, files: files, canAsk: { true },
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
        do {
            try await FileOps.trashInBackground([item], undo: nil, copies: files.copies, history: files.history,
                                                 volume: { _ in .mounted(root) }) { _ in throw CocoaError(.fileWriteOutOfSpace) }
            Issue.record("Expected the original Trash failure")
        } catch {
            #expect((error as? CocoaError)?.code == .fileWriteOutOfSpace)
        }
        try #require(chflags(item.path, UInt32(UF_IMMUTABLE)) == 0)
        defer { chflags(item.path, 0) }
        let error = try await #require(throws: POSIXError.self) {
            _ = try await denied([item], on: root, files: files)
        }
        #expect(error.code == .EPERM || error.code == .EACCES)
        try #require(chmod(tree.url(bin).path, 0o500) == 0)
        defer { chmod(tree.url(bin).path, 0o700) }
        let pending = try await denied([item], on: root, files: files)
        let plan = await Deletion.plan(.noTrash(pending), copies: files.copies)
        #expect(plan.refused == [item] && plan.choices.isEmpty)
        #expect(files.history.entries.isEmpty && tree.snapshot() == before)
    }

    @Test func aReplacementCannotInheritTheFailedMoveBeforeOrAfterThePrompt() async throws {
        let tree = try TestTree(bin + "/", "folder/a", "folder/ab", "other/a")
        let environment = try IndependentEnvironment()
        let files = environment.services.files
        try #require(chmod(tree.url(bin).path, 0o500) == 0)
        let item = tree.url("folder/a")
        let pending = try await denied([item], on: tree.root, files: files)
        let early = await Deletion.plan(.noTrash(pending), copies: files.copies)
        try #require(early.candidates == [item])
        try FileManager.default.moveItem(at: tree.url("folder"), to: tree.url("saved"))
        try tree.add(["folder/"])
        try FileManager.default.linkItem(at: tree.url("saved/a"), to: item)
        let replaced = tree.snapshot()
        let late = await Deletion.plan(.noTrash(pending), copies: files.copies)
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
