import AppKit
import Testing
@testable import Strata
@testable import StrataFiles
@testable import StrataQueue

struct LocalFileCommandsTests {
    private final class Context: LocalFileCommandContext {
        var navigationRevision = 0
        var visibilityRevision = 0
        var selectionRevision = 0
        var targetDirectory: URL?
        var selectedURLs: [URL] = []
        var rowURLs: [URL] = []
        weak var commandWindow: NSWindow?
        var transferWindow: NSWindow? { nil }
        var isOnShow: () -> Bool = { true }
        var presentAlert: BrowserWindows.Alert = { _, _, _ in }
        var undoManager: UndoManager? = {
            let undo = UndoManager()
            undo.groupsByEvent = false
            return undo
        }()
        var commandWork: Task<Void, Never>?
        var selections: [[URL]] = []
        var renames: [URL] = []
        var refreshes = 0
        var errors: [Error] = []

        func selectWhenShown(_ urls: [URL]) { selections.append(urls) }
        func renameWhenShown(_ url: URL, in directory: URL) { renames.append(url) }
        func refresh() { refreshes += 1 }
        func presentFileError(_ error: Error) { errors.append(error) }
    }

    @Test(arguments: [false, true])
    func finishedAliasesAreSelectedAndTheirErrorsShownOnlyInTheirOwnVisit(leaving: Bool) async throws {
        let tree = try TestTree("a.txt", "target/")
        let env = try IndependentEnvironment(), context = Context(), undo = try #require(context.undoManager)
        let commands = LocalFileCommands(context: context, files: env.services.files)
        context.targetDirectory = tree.url("target")
        undo.beginUndoGrouping()
        for source in ["a.txt", "gone"] {
            commands.makeAliases(of: [tree.url(source)], in: tree.url("target"))
            if leaving { context.navigationRevision += 2 }
            await context.commandWork?.value
        }
        undo.endUndoGrouping()
        #expect(context.selections.map { $0.map(\.lastPathComponent) } == (leaving ? [] : [["a.txt"]]))
        #expect(context.errors.count == (leaving ? 0 : 1) && context.refreshes == 0)
        #expect(undo.canUndo && env.services.files.history.entries.count == 1)
        #expect(tree.snapshot() == ["a.txt", "target/", "target/a.txt"])
    }

    @Test func anAcceptedAliasRetainsItsUndoWithoutRetainingThePane() async throws {
        let tree = try TestTree("a", "to/")
        let env = try IndependentEnvironment()
        var pane: Context? = Context()
        weak let released = pane
        let undo = try #require(pane?.undoManager)
        undo.beginUndoGrouping()
        let commands = LocalFileCommands(context: try #require(pane), files: env.services.files)
        commands.makeAliases(of: [tree.url("a")], in: tree.url("to"))
        let work = try #require(pane?.commandWork)
        pane = nil
        #expect(released == nil)
        await work.value
        undo.endUndoGrouping()
        #expect(undo.canUndo && env.services.files.history.entries.count == 1)
        #expect(tree.snapshot() == ["a", "to/", "to/a"])
    }

    @Test func cancellingAliasWorkDoesNotSelectOrPresentAnError() async throws {
        let tree = try TestTree("a", "to/")
        let env = try IndependentEnvironment(), context = Context()
        context.undoManager = nil
        context.targetDirectory = tree.url("to")
        let commands = LocalFileCommands(context: context, files: env.services.files)
        commands.makeAliases(of: [tree.url("a")], in: tree.url("to"))
        let work = try #require(context.commandWork)
        work.cancel()
        await work.value
        #expect(context.errors.isEmpty && context.selections.isEmpty && context.refreshes == 0)
        #expect(env.services.files.history.entries.isEmpty)
        #expect(tree.snapshot() == ["a", "to/"])
    }

    @Test(arguments: ["copy", "move", "duplicate"])
    func completedTransfersKeepTheirSelectionWithTheirOriginalVisit(_ operation: String) async throws {
        let tree = try TestTree("source/a.txt", "source/ab.txt", "source/a.txtx", "other/a.txt", "target/keep.txt")
        let before = tree.snapshot()
        let env = try IndependentEnvironment(), peer = try IndependentEnvironment()
        let context = Context(), undo = try #require(context.undoManager)
        let commands = LocalFileCommands(context: context, files: env.services.files)
        context.targetDirectory = operation == "duplicate" ? tree.url("source") : tree.url("target")
        context.selectedURLs = [tree.url("source/a.txt")]
        undo.beginUndoGrouping()
        let job = try #require(operation == "duplicate" ? commands.duplicate(context.selectedURLs) :
            commands.transfer(context.selectedURLs, into: tree.url("target"), move: operation == "move"))
        // Leaving and returning to the same folder is a different visit even though its path still matches.
        context.navigationRevision += 2
        context.selectedURLs = [tree.url("target/keep.txt")]
        await job.finished()
        undo.endUndoGrouping()
        let created = try #require(job.createdItems.first)
        let identity = try #require(FileIdentity.read(created.path))
        defer { withExtendedLifetime(tree) { TestTree.removeFromTrash(matching: [identity]) } }
        #expect(context.selections.isEmpty && context.refreshes == 0 && context.errors.isEmpty)
        #expect(context.selectedURLs == [tree.url("target/keep.txt")])
        #expect(peer.services.transfers.history.entries.isEmpty)
        #expect(env.services.transfers.history.entries.count == 1 && undo.canUndo)
        let relative = (operation == "duplicate" ? "source/" : "target/") + created.lastPathComponent
        #expect(tree.text(relative) == "source/a.txt")
        #expect(tree.snapshot() == (before.filter { operation != "move" || $0 != "source/a.txt" } + [relative]).sorted())
        undo.undo()
        await FileOps.undoWork?.value
        #expect(tree.snapshot() == before)
    }

    @Test func newFolderInsideMakesOnlyThatFolderAndUndoTakesItBack() async throws {
        let tree = try TestTree("Nature/clip.mov", "Nature 2/", "Naturex/", "Other/Nature/")
        let before = tree.snapshot()
        let windows = RecordingWindows()
        let env = try IndependentEnvironment(windows: windows.boundary), peer = try IndependentEnvironment()
        let owner = try windows.open(tree.root, services: env.services)
        defer { windows.detach() }
        let context = Context(), undo = try #require(context.undoManager)
        context.commandWindow = owner.window
        context.targetDirectory = tree.root
        context.selectedURLs = [tree.url("Nature")]
        let commands = LocalFileCommands(context: context, files: env.services.files)
        commands.newFolderInside.begin(in: tree.url("Nature"), present: windows.boundary.sheet)
        await context.commandWork?.value
        let question = try #require(windows.alerts.first)
        let field = try #require(question.accessoryView as? NSTextField)
        #expect(question.window === owner.window && question.message.contains("Nature"))
        field.stringValue = " Red "
        undo.beginUndoGrouping()
        question.answer(.alertFirstButtonReturn)
        await context.commandWork?.value
        undo.endUndoGrouping()
        let made = tree.url("Nature/Red")
        let identity = try #require(FileIdentity.read(made.path))
        defer { withExtendedLifetime(tree) { TestTree.removeFromTrash(matching: [identity]) } }
        let after = (before + ["Nature/Red/"]).sorted()
        #expect(tree.snapshot() == after)
        #expect(context.renames.isEmpty && context.selections.isEmpty && context.errors.isEmpty && context.refreshes == 1)
        let history = env.services.transfers.history
        #expect(history.entries.map(\.created) == [[made.path]])
        #expect(peer.services.transfers.history.entries.isEmpty)
        undo.undo()
        await FileOps.undoWork?.value
        #expect(tree.snapshot() == before)
        undo.redo()
        await FileOps.undoWork?.value
        #expect(tree.snapshot() == after)
        let reopened = OperationLog(storage: env.storage, copies: env.services.copies)
        let saved = try #require(reopened.entries.first)
        try await reopened.undo(saved, undoManager: nil)
        #expect(tree.snapshot() == before)
    }

    @Test(arguments: ["Red", "a/b", "a/\u{301}b", "", ".", "..", "../Red", "a:b", "a:\u{301}b",
                      "red\u{0}ignored", "red\u{7f}", String(repeating: "a", count: 256)])
    func newFolderInsideNeverTakesAnExistingNameOrAPath(_ name: String) async throws {
        let tree = try TestTree("Nature/Red/keep.txt", "Nature/a/", "a/")
        let before = tree.snapshot()
        let env = try IndependentEnvironment()
        let chosen = try await ChosenFile.chooseDirectory(tree.url("Nature"))
        await #expect(throws: CocoaError.self) {
            _ = try await env.services.files.newFolder(named: name, inside: chosen, undo: nil)
        }
        #expect(env.services.transfers.history.entries.isEmpty)
        #expect(tree.snapshot() == before)
    }

    @Test(arguments: [false, true])
    func newFolderInsideNothingThroughALinkPutInTheFoldersPlace(ancestor: Bool) async throws {
        let tree = try TestTree("Footage/Nature/", "Other/Nature/keep.txt")
        let env = try IndependentEnvironment()
        let chosen = try await ChosenFile.chooseDirectory(tree.url("Footage/Nature"))
        let path = ancestor ? "Footage" : "Footage/Nature"
        try FileManager.default.moveItem(at: tree.url(path), to: tree.url("Original"))
        try tree.add(["\(path) -> " + (ancestor ? "Other" : "Other/Nature")])
        let before = tree.snapshot()
        await #expect(throws: (any Error).self) {
            _ = try await env.services.files.newFolder(named: "Red", inside: chosen, undo: nil)
        }
        #expect(env.services.transfers.history.entries.isEmpty)
        #expect(tree.snapshot() == before)
    }

    @Test func newFolderInsideRejectsAnAnswerAfterLeavingAndReturningToTheSameSelection() async throws {
        let tree = try TestTree("Nature/clip", "Other/keep")
        let before = tree.snapshot()
        let windows = RecordingWindows()
        let env = try IndependentEnvironment(windows: windows.boundary)
        let owner = try windows.open(tree.root, services: env.services)
        defer { windows.detach() }
        let context = Context()
        context.commandWindow = owner.window
        context.selectedURLs = [tree.url("Nature")]
        context.undoManager = nil
        let commands = LocalFileCommands(context: context, files: env.services.files)
        commands.newFolderInside.begin(in: tree.url("Nature"), present: windows.boundary.sheet)
        await context.commandWork?.value
        let sheet = try #require(windows.alerts.first)
        let field = try #require(sheet.accessoryView as? NSTextField)
        field.stringValue = "Red"
        context.selectionRevision += 2
        sheet.answer(.alertFirstButtonReturn)
        await context.commandWork?.value
        #expect(tree.snapshot() == before)
        #expect(context.errors.isEmpty && context.refreshes == 0)
        #expect(env.services.transfers.history.entries.isEmpty)
    }

    @Test func newFolderInsideRefusesTheOwnersReadOnlyCopies() async throws {
        let env = try IndependentEnvironment()
        try env.state.add(["containers/Nature/keep"])
        let folder = env.state.url("containers/Nature")
        let chosen = try await ChosenFile.chooseDirectory(folder)
        try #require(env.services.copies.containerCopies.contains(folder))
        let before = TestTree.listing(of: folder)
        await #expect(throws: CocoaError.self) {
            _ = try await env.services.files.newFolder(named: "Red", inside: chosen, undo: nil)
        }
        #expect(env.services.transfers.history.entries.isEmpty)
        #expect(TestTree.listing(of: folder) == before)
    }

    @Test func newFolderInsideKeepsAReplacementThroughBothUndoPaths() async throws {
        let tree = try TestTree("Nature/keep", "Other/Red/keep")
        let env = try IndependentEnvironment()
        let undo = UndoManager()
        undo.groupsByEvent = false
        let folder = try await ChosenFile.chooseDirectory(tree.url("Nature"))
        undo.beginUndoGrouping()
        let child = try await env.services.files.newFolder(named: "Red", inside: folder, undo: undo)
        undo.endUndoGrouping()
        try FileManager.default.moveItem(at: child, to: tree.url("Original"))
        try tree.add(["Nature/Red -> Other/Red"])
        let replacement = try #require(FileIdentity.read(child.path))
        defer { withExtendedLifetime(tree) { TestTree.removeFromTrash(matching: [replacement]) } }
        let before = tree.snapshot()
        undo.undo()
        await FileOps.undoWork?.value
        #expect(tree.snapshot() == before)
        let reopened = OperationLog(storage: env.storage, copies: env.services.copies)
        let saved = try #require(reopened.entries.first)
        #expect(await !reopened.canUndo(saved))
        await #expect(throws: CocoaError.self) { try await reopened.undo(saved, undoManager: nil) }
        #expect(tree.snapshot() == before)
    }

    @Test(arguments: [false, true], [false, true])
    func creationDoesNotRenameInANewerVisit(folder: Bool, navigate: Bool) throws {
        let tree = try TestTree("a/keep.txt", "ab/keep.txt", "other/a.txt")
        let before = tree.snapshot()
        let env = try IndependentEnvironment()
        let context = Context()
        context.targetDirectory = tree.url("a")
        let commands = LocalFileCommands(context: context, files: env.services.files)
        let observer = NotificationCenter.default.addObserver(forName: .operationLogChanged,
            object: env.services.transfers.history, queue: nil) { _ in
            MainActor.assumeIsolated { if navigate { context.navigationRevision += 2 } }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        context.undoManager?.beginUndoGrouping()
        let created = try #require(folder ? commands.newFolder(in: tree.url("a")) : commands.newFile(in: tree.url("a")))
        context.undoManager?.endUndoGrouping()
        #expect(context.renames == (navigate ? [] : [created]))
        #expect(context.errors.isEmpty)
        #expect(tree.snapshot() == (before + ["a/" + created.lastPathComponent + (folder ? "/" : "")]).sorted())
    }

    @Test(arguments: [false, true])
    func cancelledTrashCannotAskAboutDeletionOrShowAnError(fallback: Bool) async throws {
        let tree = try TestTree("a", "ab", "other/a")
        let environment = try IndependentEnvironment()
        let context = Context(), item = tree.url("a")
        context.rowURLs = [item, tree.url("ab")]
        context.selectedURLs = [item]
        context.presentAlert = { _, _, answer in
            Issue.record("A cancelled request cannot ask about permanent deletion")
            answer(.alertSecondButtonReturn)
        }
        let original = try ChosenFile(item).snapshot
        let commands = LocalFileCommands(context: context, files: environment.services.files)
        let work = try #require(commands.trash([item]) { _, _ in
            withUnsafeCurrentTask { $0?.cancel() }
            if fallback { throw FileOps.NoTrash(items: [original]) }
            throw CancellationError()
        })
        await work.value
        #expect(context.errors.isEmpty && context.selections.isEmpty && context.refreshes == 1)
        #expect(tree.snapshot() == ["a", "ab", "other/", "other/a"])
    }

    @Test func pendingTrashDoesNotKeepItsClosedPaneAlive() async throws {
        let tree = try TestTree("a/inner.txt", "ab.txt", "other/a.txt", "link -> other")
        let env = try IndependentEnvironment(), peer = try IndependentEnvironment()
        defer { tree.removeFromTrash(history: env.services.transfers.history) }
        var context: Context? = Context()
        weak let closed = context
        context?.undoManager = nil
        context?.rowURLs = [tree.url("a"), tree.url("ab.txt"), tree.url("link"), tree.url("other")]
        context?.selectedURLs = [tree.url("a"), tree.url("a/inner.txt"), tree.url("link")]
        let commands = LocalFileCommands(context: try #require(context), files: env.services.files)
        // This command intentionally needs no native Undo manager; the persisted History must keep its owner.
        let selection = try #require(context?.selectedURLs)
        let work = try #require(commands.trash(selection))
        context = nil
        #expect(closed == nil)
        await work.value
        #expect(peer.services.transfers.history.entries.isEmpty)
        #expect(env.services.transfers.history.entries.first?.moves.count == 2)
        #expect(tree.snapshot() == ["ab.txt", "other/", "other/a.txt"])
    }
}
