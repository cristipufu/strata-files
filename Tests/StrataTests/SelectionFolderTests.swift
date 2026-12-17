import AppKit
import Synchronization
import Testing
@testable import Strata
@testable import StrataFiles
@testable import StrataModel
@testable import StrataQueue

@MainActor struct SelectionFolderTests {
    private struct Fixture {
        let environment: IndependentEnvironment
        let undo = UndoManager()
        var files: FileCommands { environment.services.files }
        var history: OperationLog { files.history }
        var reopened: OperationLog { OperationLog(storage: environment.storage, copies: files.copies) }

        init() throws {
            environment = try IndependentEnvironment()
        }

        func prepare(_ items: [URL], didMove: SiblingSelection.DidMove? = nil) async throws -> SiblingSelection {
            let listed = try items.map { url in
                guard let entry = FileEntry(url: url) else { throw CocoaError(.fileNoSuchFile) }
                return entry
            }
            return try await SiblingSelection.prepare(listed, copies: files.copies, didMove: didMove)
        }

        func group(_ selection: SiblingSelection) async throws -> SelectionFolder {
            try await files.group(selection, undo: undo)
        }

        func group(_ items: [URL], didMove: SiblingSelection.DidMove? = nil) async throws -> SelectionFolder {
            try await group(prepare(items, didMove: didMove))
        }

        func undoGroup() async {
            undo.undo()
            await FileOps.undoWork?.value
        }

        func redoGroup() async {
            undo.redo()
            await FileOps.undoWork?.value
        }
    }

    @Test func inlineNameAndAllMovesShareOneUndoAndOneSavedEntry() async throws {
        let tree = try TestTree("left/a/nested", "left/ab", "left/a.txt", "left/tag -> outside", "left/keep",
                                "right/a/nested", "right/a.txt", "outside/keep")
        let before = tree.snapshot()
        let fixture = try Fixture(), peer = try Fixture()
        let picked = ["left/a/nested", "left/a", "left/a.txt", "left/tag", "left/a"].map(tree.url)
        let group = try await fixture.group(picked)
        let initial = try #require(fixture.history.entries.first)
        #expect(initial.kind == .group && initial.moves.count == 3)
        let named = try await group.name("Réd 100%")
        #expect(named.path == tree.url("left/Réd 100%").path)
        let after = tree.snapshot()
        #expect(after == ["left/", "left/Réd 100%/", "left/Réd 100%/a/", "left/Réd 100%/a/nested",
                          "left/Réd 100%/a.txt", "left/Réd 100%/tag -> outside", "left/ab", "left/keep",
                          "right/", "right/a/", "right/a/nested", "right/a.txt", "outside/", "outside/keep"].sorted())
        #expect(tree.text("left/Réd 100%/a.txt") == "left/a.txt")
        let saved = try #require(fixture.history.entries.first)
        #expect(saved.id == initial.id && fixture.history.entries.count == 1)
        #expect(saved.containers == [named.path])
        #expect(Set(saved.moves.map(\.from)) == Set(["left/a", "left/a.txt", "left/tag"].map { tree.url($0).path }))
        #expect(saved.moves.allSatisfy { $0.to.hasPrefix(named.path + "/") && saved.expectation(at: $0.to).matches(at: $0.to) })
        #expect(peer.history.entries.isEmpty)
        #expect(fixture.undo.undoActionName == OperationLog.displayName(SelectionFolder.actionName))
        await fixture.undoGroup()
        #expect(!fixture.undo.canUndo && fixture.undo.canRedo)
        #expect(tree.snapshot() == before && fixture.history.entries.first?.undone == true)
        await fixture.redoGroup()
        #expect(tree.snapshot() == after && fixture.history.entries.first?.undone == false)
        let reopened = fixture.reopened
        let entry = try #require(reopened.entries.first)
        try #require(await reopened.canUndo(entry))
        let redo = UndoManager()
        redo.groupsByEvent = false
        redo.beginUndoGrouping()
        try await reopened.undo(initial, undoManager: redo)
        redo.endUndoGrouping()
        #expect(tree.snapshot() == before)
        redo.undo()
        await FileOps.undoWork?.value
        #expect(tree.snapshot() == after)
        redo.redo()
        await FileOps.undoWork?.value
        #expect(tree.snapshot() == before)
    }

    @Test(arguments: [false, true])
    func aMemberCanLendItsNameToTheNewFolder(saved: Bool) async throws {
        let tree = try TestTree("Project/keep", "Projectx/", "Notes.txt", "else/Project/other")
        let fixture = try Fixture(), before = tree.snapshot()
        let group = try await fixture.group([tree.url("Project"), tree.url("Notes.txt")])
        _ = try await group.name("Project")
        let grouped = tree.snapshot()
        #expect(tree.text("Project/Project/keep") == "Project/keep")
        let reopened = fixture.reopened, entry = try #require(reopened.entries.first)
        try #require(await reopened.canUndo(entry))
        if saved {
            let undo = UndoManager()
            try await reopened.undo(entry, undoManager: undo)
            #expect(tree.snapshot() == before)
            undo.undo()
            await FileOps.undoWork?.value
            #expect(tree.snapshot() == grouped)
        } else {
            await fixture.undoGroup()
            #expect(tree.snapshot() == before)
            await fixture.redoGroup()
            #expect(tree.snapshot() == grouped)
            await fixture.undoGroup()
            #expect(tree.snapshot() == before)
        }
    }

    @Test func aSharedNameNeverCarriesAddedItemsOutOfTheWay() async throws {
        let tree = try TestTree("Project/keep")
        let fixture = try Fixture()
        let group = try await fixture.group([tree.url("Project")])
        _ = try await group.name("Project")
        try tree.add(["Project/unrelated"])
        let before = tree.snapshot()
        let reopened = fixture.reopened, entry = try #require(reopened.entries.first)
        #expect(await !reopened.canUndo(entry))
        await fixture.undoGroup()
        #expect(tree.snapshot() == before)
    }

    @Test func aFileAddedDuringUndoRemainsInAVisibleFolder() async throws {
        let tree = try TestTree("Project/keep", "Projectx/other")
        let fixture = try Fixture(), picked = tree.url("Project"), root = tree.root
        let owner = Mutex<FileIdentity?>(nil)
        let group = try await fixture.group([picked]) { landed in
            guard landed.path == picked.path, let identity = owner.withLock({ $0 }) else { return }
            do {
                let siblings = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                let container = try #require(siblings.first { FileIdentity.read($0.path) == identity })
                try Data("new".utf8).write(to: container.appending(path: "arrival"), options: .withoutOverwriting)
            } catch { Issue.record(error) }
        }
        let named = try await group.name("Project")
        let identity = try #require(FileIdentity.read(named.path))
        owner.withLock { $0 = identity }
        await fixture.undoGroup()
        let arrival = try #require(tree.snapshot().first { $0.hasSuffix("/arrival") })
        #expect(!arrival.hasPrefix(".") && tree.text(arrival) == "new")
        #expect(tree.text("Project/keep") == "Project/keep" && tree.text("Projectx/other") == "Projectx/other")
        await fixture.redoGroup()
        #expect(tree.text("Project/Project/keep") == "Project/keep" && tree.text(arrival) == "new")
    }

    @Test(arguments: ["APFS", "ExFAT"])
    func anExternalDiskKeepsItsOwnItemsAndUndo(fileSystem: String) async throws {
        let volume = try await ScratchVolume.make(fileSystem: fileSystem)
        defer { withExtendedLifetime(volume) {} }
        let fixture = try Fixture(), folder = volume.url("Studio")
        try FileManager.default.createDirectory(at: volume.url("Studio/notes"), withIntermediateDirectories: true)
        for name in ["shot", "shot.txt", "shot2", "notes/idea"] {
            try Data(name.utf8).write(to: folder.appending(path: name))
        }
        let empty = volume.url("Studio/empty")
        try Data().write(to: empty)
        let before = TestTree.listing(of: folder)
        var picked = [volume.url("Studio/shot"), volume.url("Studio/shot.txt"), volume.url("Studio/notes")]
        let entry = try #require(FileEntry(url: empty))
        // ExFAT assigns empty files a temporary inode that changes on rename, even through an open descriptor.
        if entry.fileNumber == nil {
            await #expect(throws: (any Error).self) { try await fixture.prepare(picked + [empty]) }
            #expect(fixture.history.entries.isEmpty && TestTree.listing(of: folder) == before)
        } else {
            picked.append(empty)
        }
        let group = try await fixture.group(picked)
        _ = try await group.name("Reel")
        let inside = ["notes/", "notes/idea", "shot", "shot.txt"] + (entry.fileNumber == nil ? [] : ["empty"])
        let outside = ["Reel/", "shot2"] + (entry.fileNumber == nil ? ["empty"] : [])
        let grouped = (outside + inside.map { "Reel/" + $0 }).sorted()
        #expect(TestTree.listing(of: folder) == grouped)
        let saved = fixture.reopened
        let record = try #require(saved.entries.first)
        try #require(await saved.canUndo(record))
        await fixture.undoGroup()
        #expect(TestTree.listing(of: folder) == before)
        await fixture.redoGroup()
        #expect(TestTree.listing(of: folder) == grouped)
        let again = fixture.reopened
        try await again.undo(record, undoManager: nil)
        #expect(TestTree.listing(of: folder) == before)
    }

    @Test func occupiedDefaultNamesAreNumberedAndTypedNamesNeverReplace() async throws {
        let tree = try TestTree("picked", "held/keep")
        let fixture = try Fixture()
        let first = try await fixture.group([tree.url("picked")])
        let base = first.url.lastPathComponent
        await fixture.undoGroup()
        try tree.add(["\(base)/other"])
        let second = try await fixture.group([tree.url("picked")])
        #expect(second.url.lastPathComponent == base + " 2")
        await fixture.undoGroup()
        try tree.add(["\(base) 2 -> missing"])
        let before = tree.snapshot()
        let group = try await fixture.group([tree.url("picked")])
        #expect(group.url.lastPathComponent == base + " 3")
        let made = tree.snapshot()
        await #expect(throws: CocoaError.self) { try await group.name("held") }
        #expect(tree.snapshot() == made && tree.text("held/keep") == "held/keep")
        await fixture.undoGroup()
        #expect(tree.snapshot() == before)
    }

    @Test(arguments: ["../elsewhere", "a/\u{301}escape", "name\u{0}hidden", ".", "..", "a:b"])
    func initialNameCannotRedirectTheFolder(_ name: String) async throws {
        let tree = try TestTree("here/a", "elsewhere/keep")
        let fixture = try Fixture()
        let group = try await fixture.group([tree.url("here/a")])
        let made = tree.snapshot()
        await #expect(throws: CocoaError.self) { try await group.name(name) }
        #expect(tree.snapshot() == made)
    }

    @Test func everySourceIsCheckedBeforeThereIsAFolder() async throws {
        let tree = try TestTree("a/first", "a/locked", "ab/first", "alias -> a")
        let fixture = try Fixture()
        let before = tree.snapshot()
        let first = tree.url("a/first"), locked = tree.url("a/locked")
        try #require(chflags(locked.path, UInt32(UF_IMMUTABLE)) == 0)
        try fixture.environment.state.add(["containers/folder/a"])
        for urls in [[], [first, tree.url("a/missing")], [first, tree.url("ab/first")],
                     [tree.url("alias/first")], [first, locked], [fixture.environment.state.url("containers/folder/a")],
                     [URL(filePath: "/")], [tree.url("alias/../ab/first")]] {
            await #expect(throws: (any Error).self) { try await fixture.prepare(urls) }
        }
        #expect(throws: CocoaError.self) { try SiblingSelection.validate(Trash.home, copies: fixture.files.copies) }
        try #require(chmod(tree.url("a").path, 0o555) == 0)
        await #expect(throws: CocoaError.self) { try await fixture.prepare([first]) }
        #expect(fixture.history.entries.isEmpty && !fixture.undo.canUndo && tree.snapshot() == before)
    }

    @Test func aListedItemCannotBeReplacedBeforePreparation() async throws {
        let tree = try TestTree("a", "ab", "next")
        let fixture = try Fixture(), a = tree.url("a")
        let entry = try #require(FileEntry(url: a))
        try FileManager.default.moveItem(at: a, to: tree.url("old"))
        try FileManager.default.moveItem(at: tree.url("next"), to: a)
        let before = tree.snapshot()
        await #expect(throws: POSIXError(.ESTALE)) {
            _ = try await SiblingSelection.prepare([entry], copies: fixture.files.copies)
        }
        #expect(tree.snapshot() == before && tree.text("a") == "next")
    }

    @Test(arguments: ["item", "parent", "sameItems", "link"])
    func replacingAnItemOrParentAfterPreparationChangesNothing(_ replacement: String) async throws {
        let tree = try TestTree("in/a", "in/b", "other/a", "other/b")
        let fixture = try Fixture()
        let selection = try await fixture.prepare([tree.url("in/a"), tree.url("in/b")])
        let target = tree.url(replacement == "item" ? "in/b" : "in")
        try FileManager.default.moveItem(at: target, to: tree.url("original"))
        switch replacement {
        case "item": try tree.add(["in/b"])
        case "parent": try tree.add(["in/a", "in/b"])
        case "sameItems":
            try tree.add(["in/"])
            for name in ["a", "b"] {
                try FileManager.default.moveItem(at: tree.url("original/" + name), to: tree.url("in/" + name))
            }
        default: try tree.add(["in -> original"])
        }
        let before = tree.snapshot()
        await #expect(throws: (any Error).self) { try await fixture.group(selection) }
        #expect(tree.snapshot() == before && fixture.history.entries.isEmpty && !fixture.undo.canUndo)
    }

    @Test(arguments: [false, true])
    func midBatchConflictsRollBackWithoutReplacingNewArrivals(blockRollback: Bool) async throws {
        let tree = try TestTree("a", "ab", "b", "other/a")
        let fixture = try Fixture(), a = tree.url("a")
        let afterMove: SiblingSelection.DidMove = { destination in
            guard destination.lastPathComponent == "a", destination.path != a.path else { return }
            do {
                try "incoming".write(to: destination.deletingLastPathComponent().appending(path: "b"), atomically: true, encoding: .utf8)
                if blockRollback { try "new".write(to: a, atomically: true, encoding: .utf8) }
            } catch { Issue.record(error) }
        }
        let conflict = await #expect(throws: CocoaError.self) {
            try await fixture.group([a, tree.url("b")], didMove: afterMove)
        }
        #expect(conflict?.code == .fileWriteFileExists)
        let folder = try #require(tree.snapshot().first { $0.hasSuffix("/") && $0 != "other/" })
        #expect(conflict?.filePath == tree.url(folder + "b").path)
        #expect(tree.text(folder + "b") == "incoming")
        #expect(tree.text("b") == "b" && tree.text("ab") == "ab" && tree.text("other/a") == "other/a")
        if blockRollback {
            #expect(tree.text("a") == "new" && tree.text(folder + "a") == "a")
            let entry = try #require(fixture.history.entries.first)
            #expect(entry.moves.map(\.from) == [a.path])
            try FileManager.default.moveItem(at: a, to: tree.url("parked"))
            await fixture.undoGroup()
            #expect(tree.text("a") == "a" && tree.text("parked") == "new")
            #expect(tree.text(folder + "b") == "incoming")
        } else {
            #expect(tree.text("a") == "a" && !tree.snapshot().contains(folder + "a"))
            #expect(fixture.history.entries.isEmpty && !fixture.undo.canUndo)
        }
    }

    @Test(arguments: [false, true])
    func interruptedReplayKeepsUndoForJustTheItemsThatMoved(undoing: Bool) async throws {
        let tree = try TestTree("a", "b", "ab")
        let fixture = try Fixture(), a = tree.url("a"), b = tree.url("b")
        let intercept = Mutex<URL?>(nil)
        let group = try await fixture.group([a, b]) { landed in
            guard landed.lastPathComponent == "a",
                  let origin = intercept.withLock({ source in
                      defer { source = nil }
                      return source
                  }) else { return }
            do {
                // Both the next move and rollback of the first find new occupants.
                try Data("arrival".utf8).write(to: landed.deletingLastPathComponent().appending(path: "b"), options: .withoutOverwriting)
                try Data("another".utf8).write(to: origin, options: .withoutOverwriting)
            } catch { Issue.record(error) }
        }
        let folder = group.url
        if !undoing { await fixture.undoGroup() }
        let source = undoing ? folder.appending(path: "a") : a
        let destination = undoing ? b : folder.appending(path: "b")
        intercept.withLock { $0 = source }
        if undoing { await fixture.undoGroup() }
        else { await fixture.redoGroup() }
        #expect(try Data(contentsOf: source) == Data("another".utf8))
        #expect(try Data(contentsOf: destination) == Data("arrival".utf8))
        #expect(tree.text("ab") == "ab")
        let saved = fixture.reopened
        let active = try #require(saved.entries.first { !$0.undone })
        let returned = try #require(saved.entries.first { $0.undone })
        #expect(active.moves.map(\.from) == [(undoing ? b : a).path])
        #expect(returned.moves.map(\.from) == [(undoing ? a : b).path])
        #expect(await !saved.canUndo(active))
        try FileManager.default.moveItem(at: source, to: tree.url("another"))
        try FileManager.default.moveItem(at: destination, to: tree.url("arrival"))
        #expect(await saved.canUndo(active))
        if undoing {
            await fixture.redoGroup()
            #expect(tree.text(folder.lastPathComponent + "/a") == "a" && tree.text(folder.lastPathComponent + "/b") == "b")
        } else {
            await fixture.undoGroup()
            #expect(tree.text("a") == "a" && tree.text("b") == "b")
        }
        #expect(tree.text("another") == "another" && tree.text("arrival") == "arrival")
    }

    @Test func cancellationAfterAMoveRestoresEverythingAndCleansUp() async throws {
        let tree = try TestTree("a", "b", "keep")
        let fixture = try Fixture(), before = tree.snapshot()
        let afterMove: SiblingSelection.DidMove = { _ in withUnsafeCurrentTask { $0?.cancel() } }
        let work = Task { try await fixture.group([tree.url("a"), tree.url("b")], didMove: afterMove) }
        await #expect(throws: CancellationError.self) { try await work.value }
        #expect(tree.snapshot() == before && fixture.history.entries.isEmpty && !fixture.undo.canUndo)
    }

    @Test(arguments: ["member", "folder", "folderLink", "parentLink", "occupied"])
    func bothUndosRefuseReplacementsAndRedirects(_ replacement: String) async throws {
        let tree = try TestTree("in/a", "in/b", "other/a", "other/b")
        let fixture = try Fixture()
        let group = try await fixture.group([tree.url("in/a"), tree.url("in/b")])
        let folder = group.url, path = "in/" + folder.lastPathComponent
        switch replacement {
        case "member":
            try FileManager.default.moveItem(at: folder.appending(path: "b"), to: tree.url("saved"))
            try tree.add([path + "/b"])
        case "folder", "folderLink":
            try FileManager.default.moveItem(at: folder, to: tree.url("saved"))
            if replacement == "folder" {
                try tree.add([path + "/"])
                for item in ["a", "b"] {
                    try FileManager.default.moveItem(at: tree.url("saved/" + item), to: folder.appending(path: item))
                }
            } else { try tree.add([path + " -> saved"]) }
        case "parentLink":
            try FileManager.default.moveItem(at: tree.url("in"), to: tree.url("saved"))
            try tree.add(["in -> saved"])
        default: try tree.add(["in/b"])
        }
        let before = tree.snapshot()
        let reopened = fixture.reopened, entry = try #require(reopened.entries.first)
        #expect(await !reopened.canUndo(entry))
        await #expect(throws: CocoaError.self) { try await reopened.undo(entry, undoManager: nil) }
        await fixture.undoGroup()
        #expect(tree.snapshot() == before && fixture.history.entries.first?.undone == false)
    }

    @Test(arguments: ["folder", "link", "file"])
    func namingAndRedoNeverAdoptAReplacement(_ kind: String) async throws {
        let tree = try TestTree("a", "other/keep")
        let fixture = try Fixture()
        let group = try await fixture.group([tree.url("a")])
        let folder = group.url.lastPathComponent
        let replacement = folder + (kind == "link" ? " -> other" : kind == "folder" ? "/" : "")
        try FileManager.default.moveItem(at: group.url, to: tree.url("saved"))
        try tree.add([replacement])
        let made = tree.snapshot()
        await #expect(throws: POSIXError.self) { try await group.name("New") }
        #expect(tree.snapshot() == made)
        try FileManager.default.moveItem(at: group.url, to: tree.url("replacement"))
        try FileManager.default.moveItem(at: tree.url("saved"), to: group.url)
        await fixture.undoGroup()
        try FileManager.default.moveItem(at: tree.url("replacement"), to: group.url)
        let before = tree.snapshot()
        await fixture.redoGroup()
        #expect(tree.snapshot() == before && fixture.history.entries.first?.undone == true)
    }

    @Test func replacementDuringLandingDoesNotAcquireEitherKindOfOwnership() async throws {
        let tree = try TestTree("one", "other/keep")
        let fixture = try Fixture(), saved = tree.url("saved")
        let afterMove: SiblingSelection.DidMove = { destination in
            do {
                try FileManager.default.moveItem(at: destination, to: saved)
                try Data("replacement".utf8).write(to: destination)
            } catch { Issue.record(error) }
        }
        let group = try await fixture.group([tree.url("one")], didMove: afterMove)
        let before = tree.snapshot()
        let entry = try #require(fixture.reopened.entries.first)
        #expect(entry.expectation(at: group.url.appending(path: "one").path) == .unavailable)
        #expect(await !fixture.history.canUndo(entry))
        await fixture.undoGroup()
        #expect(tree.snapshot() == before && tree.text("saved") == "one")
    }

    @Test func changingTheDestinationDuringTheMoveRollsBackAtTheHeldDescriptors() async throws {
        let tree = try TestTree("a", "b", "other/keep")
        let fixture = try Fixture(), saved = tree.url("saved"), other = tree.url("other")
        let afterMove: SiblingSelection.DidMove = { destination in
            guard destination.lastPathComponent == "a" else { return }
            let folder = destination.deletingLastPathComponent()
            do {
                try FileManager.default.moveItem(at: folder, to: saved)
                try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: other)
            } catch { Issue.record(error) }
        }
        await #expect(throws: POSIXError.self) { try await fixture.group([tree.url("a"), tree.url("b")], didMove: afterMove) }
        #expect(fixture.history.entries.isEmpty && !fixture.undo.canUndo)
        #expect(tree.text("a") == "a" && tree.text("b") == "b")
        #expect(TestTree.listing(of: other) == ["keep"] && TestTree.listing(of: saved).isEmpty)
    }

    @Test func redoRefusesAnOccupiedMemberBeforeMovingAnyOtherItem() async throws {
        let tree = try TestTree("a", "b", "else")
        let fixture = try Fixture()
        let moves = Mutex(0)
        let group = try await fixture.group([tree.url("a"), tree.url("b")]) { _ in moves.withLock { $0 += 1 } }
        let name = group.url.lastPathComponent
        try tree.add([name + "/keep"])
        await fixture.undoGroup()
        try tree.add([name + "/b -> else"])
        let before = tree.snapshot()
        let count = moves.withLock { $0 }
        await fixture.redoGroup()
        #expect(moves.withLock { $0 } == count)
        #expect(tree.snapshot() == before && fixture.history.entries.first?.undone == true)
    }

    @Test(arguments: [false, true])
    func aLateInlineNameCannotReviveAnUndoneOrClearedEntry(cleared: Bool) async throws {
        let tree = try TestTree("one", "other")
        let fixture = try Fixture()
        let group = try await fixture.group([tree.url("one")])
        if cleared { fixture.history.clear() }
        else { await fixture.undoGroup() }
        let before = tree.snapshot()
        await #expect(throws: POSIXError.self) { try await group.name("Late") }
        #expect(tree.snapshot() == before && fixture.history.entries.count == (cleared ? 0 : 1))
    }

    @Test func undoKeepsUnrelatedContentsAndRedoReusesOnlyThatFolder() async throws {
        let tree = try TestTree("a", "ab", "b")
        let fixture = try Fixture()
        let group = try await fixture.group([tree.url("a"), tree.url("b")])
        let folder = group.url.lastPathComponent
        try tree.add(["\(folder)/added", "\(folder)/.DS_Store"])
        let after = tree.snapshot()
        await fixture.undoGroup()
        #expect(tree.snapshot() == ["a", "ab", "b", folder + "/", folder + "/added", folder + "/.DS_Store"].sorted())
        await fixture.redoGroup()
        #expect(tree.snapshot() == after)
    }
}
