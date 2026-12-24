import AppKit
import CNativeDrawingTestSupport
import Testing
@testable import Strata
@testable import StrataFiles
@testable import StrataModel
@testable import StrataQueue

struct PaneTabDropDecisionTests {
    @Test func theDecisionFollowsTheTabsAndTheGap() {
        #expect(PaneTabDrop.decision(source: (0, 0, 3), targetSide: 0, position: 3, targetCount: 3) == .reorder(to: 2))
        #expect(PaneTabDrop.decision(source: (0, 1, 3), targetSide: 0, position: 1, targetCount: 3) == .reorder(to: 1))
        #expect(PaneTabDrop.decision(source: (0, 1, 3), targetSide: 1, position: 0, targetCount: 1) == .move(to: 0))
        #expect(PaneTabDrop.decision(source: (0, 1, 3), targetSide: 1, position: 9, targetCount: 1) == .move(to: 1))
        #expect(PaneTabDrop.decision(source: (0, 0, 1), targetSide: 1, position: 0, targetCount: 2) == .refuse)
        #expect(PaneTabDrop.decision(source: nil, targetSide: 1, position: 0, targetCount: 2) == .refuse)
    }
}

/// A tab dragged within its strip reorders; dropped on the other strip it moves there. Only the tab this window named
/// for its current drag, still in the window, is moved.
@MainActor struct PaneTabDropTests {
    @MainActor private final class Fixture {
        let tree: TestTree
        let environment: IndependentEnvironment
        let controller: BrowserWindowController
        private var tabPasteboards: [NSPasteboard] = []
        let clock = TestClock()

        init(secondPane: String? = "b") throws {
            tree = try TestTree(["a/", "b/", "b/one.txt", "b/two.txt", "b/one more.txt", "c/", "a/sub/"])
            environment = try IndependentEnvironment()
            _ = NSApplication.shared
            controller = BrowserWindowController(location: tree.url("a"), secondPane: secondPane.map(tree.url),
                                                 services: environment.services)
            controller.split.splitView.autosaveName = nil
            controller.window?.setFrameAutosaveName("")
        }

        func loaded() async {
            for pane in controller.allPanes { await pane.browser.directoryReads.task?.value }
        }

        func strip(_ side: Int) -> PaneTabStrip { controller.sides[side].container.strip }

        func prepareFileDrag() async throws {
            await loaded()
            for tab in controller.allPanes {
                try #require(tab.browser.isLoaded)
                tab.browser.setMode(.list, remember: false)
            }
            await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
            controller.window?.contentView?.superview?.layoutSubtreeIfNeeded()
            for side in controller.sides {
                side.container.strip.fileDrag.time = { [clock] in clock.now().timeIntervalSince1970 }
                side.container.strip.fileDrag.delay = { 0.5 }
            }
        }

        func point(_ drag: FileDrag, at tab: Pane) throws {
            let side = try #require(controller.side(of: tab))
            let strip = strip(side)
            let frame = try #require(strip.tabFrame(ObjectIdentifier(tab)))
            drag.draggingLocation = strip.convert(NSPoint(x: frame.midX, y: frame.midY), to: nil)
        }

        func hover(_ drag: FileDrag, over tab: Pane) throws {
            let strip = strip(try #require(controller.side(of: tab)))
            try point(drag, at: tab)
            _ = strip.draggingEntered(drag)
            clock.advance(by: 0.5)
            _ = strip.draggingUpdated(drag)
            try #require(controller.pane === tab)
            strip.draggingExited(drag)
        }

        func drag(carrying token: String?) -> FileDrag {
            let drag = FileDrag([])
            tabPasteboards.append(drag.draggingPasteboard)
            if let token { drag.draggingPasteboard.setString(token, forType: .paneTab) }
            return drag
        }

        func order() -> [[ObjectIdentifier]] {
            controller.sides.map { $0.tabs.map(ObjectIdentifier.init) }
        }

        func close() {
            tabPasteboards.forEach { $0.releaseGlobally() }
            tabPasteboards.removeAll()
            controller.allPanes.forEach { $0.stopBackgroundWork() }
            controller.window?.contentViewController = nil
            controller.close()
        }
    }

    @Test func aDropOnTheSameStripReorders() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let controller = fixture.controller
        await fixture.loaded()
        let second = try #require(controller.openPaneTab(at: fixture.tree.url("c"), inSide: 0))
        let third = try #require(controller.openPaneTab(at: fixture.tree.url("a/sub"), inSide: 0))
        #expect(controller.sides[0].tabs.count == 3 && controller.sides[0].pane === third)
        let tabs = controller.sides[0].tabs
        let moved = tabs[0]
        let token = controller.dragToken(for: moved)
        #expect(controller.dropTab(token: token, onSide: 0, at: 3))
        #expect(controller.sides[0].tabs.map(ObjectIdentifier.init) == [tabs[1], tabs[2], tabs[0]].map(ObjectIdentifier.init))
        #expect(controller.sides[0].pane === third)
        #expect(controller.sides[0].tabs[0] === second)
    }

    @Test func aDropOnTheOtherStripMovesTheSamePaneThereShownAndFocused() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let controller = fixture.controller
        await fixture.loaded()
        let moved = try #require(controller.openPaneTab(at: fixture.tree.url("c"), inSide: 0))
        let other = controller.sides[0].tabs[0]
        let right = controller.sides[1].pane
        let token = controller.dragToken(for: moved)
        let drag = fixture.drag(carrying: token)
        #expect(fixture.strip(1).draggingEntered(drag) == .move)
        #expect(fixture.strip(1).performDragOperation(drag))
        #expect(controller.sides[1].tabs.count == 2 && controller.sides[1].tabs.contains { $0 === right })
        #expect(controller.sides[1].tabs.contains { $0 === moved })
        #expect(controller.sides[1].pane === moved && controller.pane === moved)
        #expect(controller.sides[0].tabs.map(ObjectIdentifier.init) == [ObjectIdentifier(other)])
    }

    @Test func aTabDragWritesOnlyTheWindowsTokenAndFilesOutsideTabsAreRefused() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let controller = fixture.controller
        await fixture.loaded()
        let tab = try #require(controller.openPaneTab(at: fixture.tree.url("c"), inSide: 0))
        let strip = fixture.strip(0)
        let item = try #require(strip.dragItem(for: ObjectIdentifier(tab)))
        let token = try #require(item.string(forType: .paneTab))
        #expect(item.types == [.paneTab])
        #expect(controller.dropTab(token: token, onSide: 0, at: 0))

        let files = FileDrag(fixture.tree.url("a"))
        defer { files.draggingPasteboard.releaseGlobally() }
        files.draggingLocation = strip.convert(NSPoint(x: -1, y: 1), to: nil)
        #expect(strip.draggingEntered(files) == [])
        #expect(!strip.performDragOperation(files))
        #expect(strip.draggingEntered(fixture.drag(carrying: token)) == .move)
        #expect(Set(strip.registeredDraggedTypes) == Set([.paneTab] + FileDrop.types))
    }

    @Test func aTokenThatDoesNotBelongToTheWindowChangesNothing() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let other = try Fixture()
        defer { other.close() }
        let controller = fixture.controller
        await fixture.loaded()
        await other.loaded()
        let moved = try #require(controller.openPaneTab(at: fixture.tree.url("c"), inSide: 0))
        let foreign = try #require(other.controller.openPaneTab(at: other.tree.url("c"), inSide: 0))
        let before = fixture.order()
        let foreignToken = other.controller.dragToken(for: foreign)
        #expect(!controller.dropTab(token: foreignToken, onSide: 1, at: 0))
        let strip = fixture.strip(1)
        let drag = fixture.drag(carrying: foreignToken)
        #expect(!strip.performDragOperation(drag))
        #expect(!controller.dropTab(token: "not a token", onSide: 1, at: 0))
        let withoutTab = fixture.drag(carrying: nil)
        #expect(strip.draggingEntered(withoutTab) == [])
        #expect(!strip.performDragOperation(withoutTab))
        #expect(fixture.order() == before)

        let stale = controller.dragToken(for: moved)
        _ = controller.dragToken(for: controller.sides[0].tabs[0])
        #expect(!controller.dropTab(token: stale, onSide: 1, at: 0))
        #expect(fixture.order() == before)
    }

    @Test func aClosedTabAndALastTabAreNotMoved() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let controller = fixture.controller
        await fixture.loaded()
        let closed = try #require(controller.openPaneTab(at: fixture.tree.url("c"), inSide: 0))
        let token = controller.dragToken(for: closed)
        #expect(controller.closeTab(closed))
        let before = fixture.order()
        #expect(!controller.dropTab(token: token, onSide: 1, at: 0))
        #expect(fixture.order() == before)

        let only = controller.sides[1].pane
        #expect(!controller.dropTab(token: controller.dragToken(for: only), onSide: 0, at: 0))
        #expect(fixture.order() == before)
    }

    @Test func aDropWhileARenameWaitsForConfirmationChangesNothing() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let controller = fixture.controller
        await fixture.loaded()
        let moved = try #require(controller.openPaneTab(at: fixture.tree.url("c"), inSide: 0))
        let browser = controller.sides[1].pane.browser
        var answer: ((String) -> Void)?
        browser.confirmRename = { _, _, _, commit in answer = commit }
        browser.beginRename(fixture.tree.url("b/one.txt"))
        let field = try #require(browser.inlineRename.field)
        try #require(field.currentEditor() != nil)
        field.stringValue = "one.md"
        let before = fixture.order()
        let token = controller.dragToken(for: moved)
        #expect(!controller.dropTab(token: token, onSide: 1, at: 0))
        #expect(answer != nil && browser.renameConfirmationPending)
        #expect(fixture.order() == before)
    }

    // MARK: - Dragging files onto a tab

    @Test(arguments: [false, true])
    func aDirectDropUsesTheBackgroundFolderAndTheKeysAtRelease(copy: Bool) async throws {
        let fixture = try Fixture(secondPane: nil)
        defer { fixture.close() }
        let controller = fixture.controller, tree = fixture.tree, strip = fixture.strip(0)
        let target = controller.pane
        let source = try #require(controller.openPaneTab(at: tree.url("b")))
        try await fixture.prepareFileDrag()
        let before = tree.snapshot()
        let selected = ["b/one.txt", "b/two.txt"]
        let drag = FileDrag(selected.map(tree.url), offering: [.move, .copy])
        defer { drag.draggingPasteboard.releaseGlobally() }
        try fixture.point(drag, at: target)
        let undo = try #require(controller.window?.undoManager)
        undo.groupsByEvent = false
        let queue = controller.services.transfers
        defer { tree.removeFromTrash(history: queue.history) }
        #expect(strip.draggingEntered(drag) == .move)
        #expect(queue.jobs.isEmpty)
        if copy { drag.dragModifiers = .option }
        undo.beginUndoGrouping()
        do {
            defer { undo.endUndoGrouping() }
            try #require(strip.performDragOperation(drag))
            strip.draggingEnded(drag)
            #expect(controller.pane === source)
            drag.dragModifiers = []
            await target.browser.fileDrops.settled()
            let job = try #require(queue.jobs.first as? TransferJob)
            await job.finished()
            try #require(job.state == .finished && job.failures.isEmpty)
        }
        #expect(controller.pane === source)
        #expect(queue.jobs.count == 1 && queue.history.entries.count == 1)
        let remaining = before.filter { copy || !selected.contains($0) }
        #expect(tree.snapshot() == (remaining + ["a/one.txt", "a/two.txt"]).sorted())
        #expect(tree.text("a/one.txt") == "b/one.txt" && tree.text("a/two.txt") == "b/two.txt")
        try #require(undo.canUndo)
        undo.undo()
        await FileOps.undoWork?.value
        #expect(tree.snapshot() == before)
    }

    @Test func hoveringShowsTheTabAndTheSameDragCanLandInItsSubfolder() async throws {
        let fixture = try Fixture(secondPane: nil)
        defer { fixture.close() }
        let controller = fixture.controller, tree = fixture.tree, strip = fixture.strip(0)
        let target = controller.pane
        let source = try #require(controller.openPaneTab(at: tree.url("b")))
        try await fixture.prepareFileDrag()
        let before = tree.snapshot()
        let selected = ["b/one.txt", "b/two.txt"]
        source.browser.select(selected.map(tree.url))
        let drag = FileDrag(source.browser.selectedURLs, offering: [.move, .copy])
        defer { drag.draggingPasteboard.releaseGlobally() }
        try fixture.point(drag, at: target)
        #expect(strip.wantsPeriodicDraggingUpdates())
        #expect(strip.draggingEntered(drag) == .move)
        fixture.clock.advance(by: 0.25)
        #expect(strip.draggingUpdated(drag) == .move)
        #expect(controller.pane === source)
        fixture.clock.advance(by: 0.25)
        #expect(strip.draggingUpdated(drag) == .move)
        try #require(controller.pane === target)
        strip.draggingExited(drag)
        let queue = controller.services.transfers
        #expect(queue.jobs.isEmpty && tree.snapshot() == before)
        let browser = target.browser
        let sub = try #require(browser.allRows.first { $0.url.lastPathComponent == "sub" })
        try #require(browser.outlineView(browser.outlineView, acceptDrop: drag, item: sub, childIndex: NSOutlineViewDropOnItemIndex))
        strip.draggingEnded(drag)
        #expect(controller.pane === source)
        #expect(target.location.fileViewKey == tree.url("a").fileViewKey)
        await browser.fileDrops.settled()
        let job = try #require(queue.jobs.first as? TransferJob)
        await job.finished()
        #expect(tree.snapshot() == (before.filter { !selected.contains($0) } + ["a/sub/one.txt", "a/sub/two.txt"]).sorted())
        let entry = try #require(queue.history.entries.first)
        try await queue.history.undo(entry, undoManager: nil)
        #expect(tree.snapshot() == before)
    }

    @Test func theDelayRestartsOnAnotherTabAndEndsOnExitOrCancellation() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let controller = fixture.controller, tree = fixture.tree, strip = fixture.strip(0)
        let first = controller.pane
        let next = try #require(controller.openPaneTab(at: tree.url("a")))
        let shown = try #require(controller.openPaneTab(at: tree.url("c")))
        try await fixture.prepareFileDrag()
        let before = tree.snapshot()
        let drag = FileDrag(tree.url("b/one.txt"))
        defer { drag.draggingPasteboard.releaseGlobally() }
        try fixture.point(drag, at: first)
        #expect(strip.draggingEntered(drag) == .copy)
        fixture.clock.advance(by: 0.375)
        try fixture.point(drag, at: next)
        #expect(strip.draggingUpdated(drag) == .copy)
        fixture.clock.advance(by: 0.25)
        #expect(strip.draggingUpdated(drag) == .copy)
        #expect(controller.pane === shown)
        strip.draggingExited(drag)
        fixture.clock.advance(by: 1)
        #expect(!strip.performDragOperation(drag))
        #expect(strip.draggingEntered(drag) == .copy)
        #expect(controller.pane === shown)
        fixture.clock.advance(by: 0.5)
        #expect(strip.draggingUpdated(drag) == .copy)
        #expect(controller.pane === next)
        strip.draggingEnded(drag)
        #expect(controller.pane === shown && controller.tabFileDrag == nil)
        #expect(!strip.performDragOperation(drag))
        #expect(controller.services.transfers.jobs.isEmpty && tree.snapshot() == before)
    }

    @Test func aDropOnTheOtherStripUsesItsDisplayedColumnEvenWithSpringLoadingOff() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let controller = fixture.controller, tree = fixture.tree, strip = fixture.strip(0)
        let target = controller.pane
        let shown = try #require(controller.openPaneTab(at: tree.url("c")))
        try await fixture.prepareFileDrag()
        let before = tree.snapshot()
        try #require(controller.focusTab(target))
        target.browser.setMode(.columns, remember: false)
        target.browser.columns.select([tree.url("a/sub")], scroll: false)
        try #require(target.displayedFolder?.fileViewKey == tree.url("a/sub").fileViewKey)
        try #require(controller.focusTab(shown))
        let right = controller.sides[1].pane
        try #require(controller.focusTab(right))
        strip.fileDrag.delay = { nil }
        let drag = FileDrag([tree.url("b/one.txt")], offering: [.move, .copy])
        defer { drag.draggingPasteboard.releaseGlobally() }
        try fixture.point(drag, at: target)
        #expect(strip.draggingEntered(drag) == .move)
        fixture.clock.advance(by: 10)
        #expect(strip.draggingUpdated(drag) == .move)
        try #require(strip.performDragOperation(drag))
        await target.browser.fileDrops.settled()
        let queue = controller.services.transfers
        let job = try #require(queue.jobs.first as? TransferJob)
        await job.finished()
        #expect(controller.pane === right && controller.sides[0].pane === shown)
        #expect(tree.snapshot() == (before.filter { $0 != "b/one.txt" } + ["a/sub/one.txt"]).sorted())
        let entry = try #require(queue.history.entries.first)
        try await queue.history.undo(entry, undoManager: nil)
        #expect(tree.snapshot() == before)
    }

    @Test func aPromisedFileCanLandOnTheTabAfterItComesForward() async throws {
        let fixture = try Fixture(secondPane: nil)
        defer { fixture.close() }
        let controller = fixture.controller, tree = fixture.tree, strip = fixture.strip(0)
        let target = controller.pane
        let source = try #require(controller.openPaneTab(at: tree.url("b")))
        try await fixture.prepareFileDrag()
        let before = tree.snapshot()
        let drag = FileDrag(promising: ["attachment.txt": "promised"])
        defer { drag.draggingPasteboard.releaseGlobally() }
        try fixture.point(drag, at: target)
        #expect(strip.draggingEntered(drag) == .copy)
        await controller.services.copies.promisedDrops.prepare(for: drag.draggingSequenceNumber).value
        fixture.clock.advance(by: 0.5)
        #expect(strip.draggingUpdated(drag) == .copy)
        try #require(controller.pane === target)
        try #require(strip.performDragOperation(drag))
        strip.draggingEnded(drag)
        #expect(controller.pane === source)
        let queue = controller.services.transfers
        defer { tree.removeFromTrash(history: queue.history) }
        let deadline = ContinuousClock.now + .seconds(10)
        while queue.jobs.isEmpty && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let job = try #require(queue.jobs.first as? TransferJob)
        await job.finished()
        #expect(tree.text("a/attachment.txt") == "promised")
        #expect(tree.snapshot() == (before + ["a/attachment.txt"]).sorted())
        let entry = try #require(queue.history.entries.first)
        try await queue.history.undo(entry, undoManager: nil)
        #expect(tree.snapshot() == before)
    }

    @Test(arguments: [false, true])
    func aDropInsideThePreviewSurvivesItsDismissalAndRestoresBothTabs(copy: Bool) async throws {
        let fixture = try Fixture(secondPane: nil)
        defer { fixture.close() }
        let controller = fixture.controller, tree = fixture.tree, target = controller.pane
        let source = try #require(controller.openPaneTab(at: tree.url("b")))
        try await fixture.prepareFileDrag()
        let selected = ["b/one.txt", "b/two.txt"]
        let drag = FileDrag(selected.map(tree.url), offering: [.move, .copy])
        defer { drag.draggingPasteboard.releaseGlobally() }
        let before = tree.snapshot()
        let history = PaneHistory(back: [.folder(tree.url("c"))], forward: [.folder(tree.url("b"))])
        target.history = history
        try fixture.hover(drag, over: target)
        let revision = target.browser.navigationRevision
        target.browser.select([tree.url("a/sub")])
        target.browser.springLoad(tree.url("a/sub"), drag: drag.draggingSequenceNumber)
        let preview = try #require(controller.tabFileDrag?.folders)
        await preview.browser.directoryReads.task?.value
        try #require(preview.browser.isLoaded && preview.window === controller.window)
        let queue = controller.services.transfers
        defer { tree.removeFromTrash(history: queue.history) }
        #expect(queue.jobs.isEmpty)
        if copy { drag.dragModifiers = .option }
        let browser = preview.browser
        try #require(browser.outlineView(browser.outlineView, acceptDrop: drag, item: nil, childIndex: NSOutlineViewDropOnItemIndex))
        fixture.strip(0).draggingEnded(drag)
        drag.dragModifiers = []
        #expect(controller.pane === source && controller.tabFileDrag == nil)
        #expect(preview.superview == nil && target.browser.tabFileDrag == nil)
        #expect(target.history == history && target.location.fileViewKey == tree.url("a").fileViewKey)
        #expect(target.browser.navigationRevision == revision)
        #expect(target.browser.selectedURLs.map(\.fileViewKey) == [tree.url("a/sub").fileViewKey])
        await target.browser.fileDrops.settled()
        let job = try #require(queue.jobs.first as? TransferJob)
        await job.finished()
        try #require(job.state == .finished && job.failures.isEmpty)
        #expect(controller.pane === source)
        #expect(tree.snapshot() == (before.filter { copy || !selected.contains($0) } + ["a/sub/one.txt", "a/sub/two.txt"]).sorted())
        #expect(tree.text("a/sub/one.txt") == "b/one.txt" && tree.text("a/sub/two.txt") == "b/two.txt")
        let entry = try #require(queue.history.entries.first)
        try await queue.history.undo(entry, undoManager: nil)
        #expect(tree.snapshot() == before)
    }

    @Test(arguments: [false, true])
    func theParentRowOnlyRetracesTheDragAndNeverChangesHiddenFiles(hidden: Bool) async throws {
        let fixture = try Fixture(secondPane: nil)
        defer { fixture.close() }
        let controller = fixture.controller, tree = fixture.tree, target = controller.pane
        fixture.environment.preferences.showHidden = hidden
        try tree.add(["a/sub/deep/", "a/sub/.secret"])
        let source = try #require(controller.openPaneTab(at: tree.url("b")))
        try await fixture.prepareFileDrag()
        let drag = FileDrag(tree.url("b/one.txt"))
        defer { drag.draggingPasteboard.releaseGlobally() }
        let before = tree.snapshot()
        try fixture.hover(drag, over: target)
        let session = try #require(controller.tabFileDrag)
        #expect(session.folders == nil)
        target.browser.springLoad(tree.url("a/sub"), drag: drag.draggingSequenceNumber)
        let folders = try #require(session.folders)
        await folders.browser.directoryReads.task?.value
        controller.window?.contentView?.superview?.layoutSubtreeIfNeeded()
        #expect(!folders.upRow.visibleRect.isEmpty)
        #expect(folders.upRow.parentFolder?.fileViewKey == tree.url("a").fileViewKey)
        #expect(folders.browser.allRows.contains { $0.url.lastPathComponent == ".secret" } == hidden)
        folders.browser.springLoad(tree.url("a/sub/deep"), drag: drag.draggingSequenceNumber)
        await folders.browser.directoryReads.task?.value
        #expect(folders.upRow.parentFolder?.fileViewKey == tree.url("a/sub").fileViewKey)
        let row = folders.upRow
        row.hover.time = { [clock = fixture.clock] in clock.now().timeIntervalSince1970 }
        row.hover.delay = { 0.5 }
        #expect(row.draggingEntered(drag) == .copy)
        fixture.clock.advance(by: 0.25)
        #expect(row.draggingUpdated(drag) == .copy)
        row.draggingExited(drag)
        fixture.clock.advance(by: 0.5)
        #expect(row.draggingEntered(drag) == .copy)
        #expect(folders.browser.directory?.fileViewKey == tree.url("a/sub/deep").fileViewKey)
        fixture.clock.advance(by: 0.5)
        #expect(row.draggingUpdated(drag).isEmpty)
        await folders.browser.directoryReads.task?.value
        #expect(folders.browser.directory?.fileViewKey == tree.url("a/sub").fileViewKey)
        #expect(folders.upRow.parentFolder?.fileViewKey == tree.url("a").fileViewKey)
        fixture.clock.advance(by: 1)
        #expect(row.draggingUpdated(drag).isEmpty && !row.performDragOperation(drag))
        #expect(folders.superview != nil)
        row.draggingExited(drag)
        #expect(row.draggingEntered(drag) == .copy)
        fixture.clock.advance(by: 0.5)
        #expect(row.draggingUpdated(drag).isEmpty)
        #expect(!folders.browser.acceptFileDrop([tree.url("b/one.txt")], into: tree.url("a/sub"), info: drag))
        #expect(folders.superview == nil && session.folders == nil)
        #expect(controller.pane === target && target.location.fileViewKey == tree.url("a").fileViewKey)
        target.browser.springLoad(tree.url("a/sub"), drag: drag.draggingSequenceNumber)
        let pending = try #require(session.folders)
        fixture.strip(0).draggingEnded(drag)
        await pending.browser.directoryReads.task?.value
        #expect(pending.superview == nil && controller.pane === source)
        #expect(fixture.environment.preferences.showHidden == hidden)
        #expect(controller.services.transfers.jobs.isEmpty && tree.snapshot() == before)
    }

    @Test func aDropOnTheParentRowUsesTheParentAndOnlyTheDraggedFiles() async throws {
        let fixture = try Fixture(secondPane: nil)
        defer { fixture.close() }
        let controller = fixture.controller, tree = fixture.tree, target = controller.pane
        try tree.add(["a/sub/deep/"])
        let source = try #require(controller.openPaneTab(at: tree.url("b")))
        try await fixture.prepareFileDrag()
        let before = tree.snapshot()
        let drag = FileDrag([tree.url("b/one.txt")], offering: [.move, .copy])
        defer { drag.draggingPasteboard.releaseGlobally() }
        try fixture.hover(drag, over: target)
        target.browser.springLoad(tree.url("a/sub"), drag: drag.draggingSequenceNumber)
        let folders = try #require(controller.tabFileDrag?.folders)
        await folders.browser.directoryReads.task?.value
        folders.browser.springLoad(tree.url("a/sub/deep"), drag: drag.draggingSequenceNumber)
        await folders.browser.directoryReads.task?.value
        #expect(folders.upRow.draggingEntered(drag) == .move)
        try #require(folders.upRow.performDragOperation(drag))
        fixture.strip(0).draggingEnded(drag)
        await target.browser.fileDrops.settled()
        let queue = controller.services.transfers
        let job = try #require(queue.jobs.first as? TransferJob)
        await job.finished()
        #expect(controller.pane === source && folders.superview == nil)
        #expect(tree.snapshot() == (before.filter { $0 != "b/one.txt" } + ["a/sub/one.txt"]).sorted())
        let entry = try #require(queue.history.entries.first)
        try await queue.history.undo(entry, undoManager: nil)
        #expect(tree.snapshot() == before)
    }

    @Test func cancellationAfterCrossingTwoStripsRestoresTheOriginalFocusAndColumn() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let controller = fixture.controller, tree = fixture.tree, left = controller.pane
        try tree.add(["a/sub/deep/"])
        let right = controller.sides[1].pane
        let shown = try #require(controller.openPaneTab(at: tree.url("c"), inSide: 0))
        let source = try #require(controller.openPaneTab(at: tree.url("b"), inSide: 1))
        try await fixture.prepareFileDrag()
        try #require(controller.focusTab(left))
        left.browser.setMode(.columns, remember: false)
        left.browser.columns.select([tree.url("a/sub")], scroll: false)
        try #require(controller.showTab(shown) && controller.focusTab(source))
        let drag = FileDrag(tree.url("b/one.txt"))
        let other = FileDrag(tree.url("b/two.txt"))
        defer {
            drag.draggingPasteboard.releaseGlobally()
            other.draggingPasteboard.releaseGlobally()
        }
        try fixture.hover(drag, over: right)
        try fixture.hover(drag, over: left)
        fixture.strip(1).draggingEnded(other)
        #expect(controller.pane === left)
        try #require(left.browser.columns.previewDropFolder?(tree.url("a/sub/deep"), drag.draggingSequenceNumber) == true)
        let preview = try #require(controller.tabFileDrag?.folders)
        fixture.strip(0).draggingEnded(drag)
        fixture.strip(1).draggingEnded(drag)
        #expect(preview.superview == nil && controller.tabFileDrag == nil)
        #expect(left.displayedFolder?.fileViewKey == tree.url("a/sub").fileViewKey)
        #expect(controller.pane === source && controller.sides[0].pane === shown)
        #expect(controller.services.transfers.jobs.isEmpty)
    }

    @Test func closingTheWindowDuringAPreviewDiscardsTheTemporaryViewAndAnyLateDrop() async throws {
        let fixture = try Fixture(secondPane: nil)
        defer { fixture.close() }
        let controller = fixture.controller, tree = fixture.tree, target = controller.pane
        let source = try #require(controller.openPaneTab(at: tree.url("b")))
        try await fixture.prepareFileDrag()
        let drag = FileDrag(tree.url("b/one.txt"))
        defer { drag.draggingPasteboard.releaseGlobally() }
        try fixture.hover(drag, over: target)
        target.browser.springLoad(tree.url("a/sub"), drag: drag.draggingSequenceNumber)
        let preview = try #require(controller.tabFileDrag?.folders)
        await preview.browser.directoryReads.task?.value
        try #require(preview.upRow.draggingEntered(drag) == .copy)
        controller.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: controller.window))
        #expect(controller.pane === source && controller.tabFileDrag == nil)
        #expect(preview.superview == nil && !preview.upRow.performDragOperation(drag))
        #expect(controller.services.transfers.jobs.isEmpty)
    }

    @Test(arguments: [false, true])
    func thePreviewPathHasItsOwnRowBelowTheTabs(dark: Bool) async throws {
        let fixture = try Fixture(secondPane: nil)
        defer { fixture.close() }
        let controller = fixture.controller, tree = fixture.tree, target = controller.pane
        let window = try #require(controller.window)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.setContentSize(NSSize(width: 940, height: 525))
        controller.split.splitViewItems.first?.isCollapsed = true
        _ = try #require(controller.openPaneTab(at: tree.url("b")))
        try await fixture.prepareFileDrag()
        let drag = FileDrag(tree.url("b/one.txt"))
        defer { drag.draggingPasteboard.releaseGlobally() }
        try fixture.hover(drag, over: target)
        target.browser.springLoad(tree.url("a/sub"), drag: drag.draggingSequenceNumber)
        let preview = try #require(controller.tabFileDrag?.folders)
        await preview.browser.directoryReads.task?.value
        window.contentView?.superview?.layoutSubtreeIfNeeded()
        let strip = fixture.strip(0), row = preview.upRow
        let path = row.convert(row.bounds, to: nil)
        #expect(path.height >= 28)
        #expect(path.maxY <= strip.convert(strip.bounds, to: nil).minY + 0.5)
        #expect(preview.browser.view.convert(preview.browser.view.bounds, to: nil).maxY <= path.minY + 0.5)
        let frame = preview.convert(path, from: nil)
        let bitmap = try #require(preview.bitmapImageRepForCachingDisplay(in: frame))
        preview.cacheDisplay(in: frame, to: bitmap)
        let background = try #require(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2))
        #expect(background.alphaComponent == 1)
        #expect(preview.isOpaque)
        // AppKit reads only this constant during background drag-image conversion.
        nonisolated(unsafe) let view = preview
        let geometry = await Task.detached {
            (STDrawingProbeIsMainThread(), view.isOpaque, STReadViewIsOpaque(view))
        }.value
        #expect(!geometry.0 && geometry.1 && geometry.2)
        fixture.strip(0).draggingEnded(drag)
    }

    @Test func aTabDropNeverFallsBackToAnotherFolder() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let controller = fixture.controller, tree = fixture.tree, strip = fixture.strip(0)
        let target = controller.pane
        let shown = try #require(controller.openPaneTab(at: tree.url("c")))
        try await fixture.prepareFileDrag()
        let before = tree.snapshot()
        let drag = FileDrag(tree.url("b/one.txt"))
        let parent = FileDrag([tree.url("a")], offering: [.move, .copy])
        defer {
            drag.draggingPasteboard.releaseGlobally()
            parent.draggingPasteboard.releaseGlobally()
        }
        try fixture.point(parent, at: target)
        #expect(strip.draggingEntered(parent).isEmpty)
        #expect(!strip.performDragOperation(parent))
        try fixture.point(drag, at: target)
        #expect(strip.draggingEntered(drag) == .copy)
        try fixture.point(drag, at: shown)
        #expect(!strip.performDragOperation(drag))
        let plus = strip.newButtonFrame
        drag.draggingLocation = strip.convert(NSPoint(x: plus.midX, y: plus.midY), to: nil)
        #expect(strip.draggingEntered(drag).isEmpty)
        #expect(!strip.performDragOperation(drag))
        try fixture.point(drag, at: target)
        #expect(strip.draggingEntered(drag) == .copy)
        controller.go(.folder(tree.url("a/sub")), in: target)
        await fixture.loaded()
        #expect(!strip.performDragOperation(drag))
        target.deferred = .recents
        #expect(strip.draggingEntered(drag).isEmpty)
        #expect(!strip.performDragOperation(drag))
        target.deferred = nil
        controller.go(.recents, in: target)
        #expect(strip.draggingEntered(drag).isEmpty)
        #expect(!strip.performDragOperation(drag))
        for tab in controller.allPanes { await tab.browser.fileDrops.settled() }
        #expect(controller.services.transfers.jobs.isEmpty && tree.snapshot() == before)
    }

    private final class EndEditing: NSObject, NSTextFieldDelegate {
        var then: (() -> Void)?

        func controlTextDidEndEditing(_ notification: Notification) {
            let action = then
            then = nil
            action?()
        }
    }

    @Test(arguments: [1, 2])
    func aPreviewStartedWhileEndingAnEditKeepsTheNewerTab(sequence: Int) async throws {
        let fixture = try Fixture(secondPane: nil)
        defer { fixture.close() }
        let controller = fixture.controller, first = controller.pane, tree = fixture.tree
        let next = try #require(controller.openPaneTab(at: tree.url("c")))
        let source = try #require(controller.openPaneTab(at: tree.url("b")))
        try await fixture.prepareFileDrag()
        let field = NSTextField(string: "Editing")
        let delegate = EndEditing()
        field.delegate = delegate
        delegate.then = { controller.previewTab(next, drag: sequence) }
        source.browser.view.addSubview(field)
        field.selectText(nil)
        try #require(field.currentEditor() != nil)
        controller.previewTab(first, drag: 1)
        try #require(delegate.then == nil)
        #expect(controller.pane === next)
        #expect(controller.tabFileDrag?.receiver(for: sequence) === next.browser)
        if sequence != 1 { controller.endTabPreview(drag: 1) }
        #expect(controller.pane === next)
        controller.endTabPreview(drag: sequence)
        #expect(controller.pane === source)
        #expect(controller.services.transfers.jobs.isEmpty)
    }

    @Test func aCoveredFolderCannotRedirectThePreview() async throws {
        let fixture = try Fixture(secondPane: nil)
        defer { fixture.close() }
        let controller = fixture.controller, target = controller.pane, tree = fixture.tree
        try tree.add(["a/neighbor/", "a/sub/inside/"])
        _ = try #require(controller.openPaneTab(at: tree.url("b")))
        try await fixture.prepareFileDrag()
        let drag = FileDrag(tree.url("b/one.txt"))
        defer { drag.draggingPasteboard.releaseGlobally() }
        try fixture.hover(drag, over: target)
        target.browser.springLoad(tree.url("a/sub"), drag: drag.draggingSequenceNumber)
        let overlay = try #require(controller.tabFileDrag?.folders)
        await overlay.browser.directoryReads.task?.value
        target.browser.springLoad(tree.url("a/neighbor"), drag: drag.draggingSequenceNumber)
        await overlay.browser.directoryReads.task?.value
        #expect(overlay.browser.directory?.fileViewKey == tree.url("a/sub").fileViewKey)
        #expect(!target.browser.acceptFileDrop([tree.url("b/one.txt")], into: tree.url("a/neighbor"), info: drag))
        overlay.browser.springLoad(tree.url("a/sub/inside"), drag: drag.draggingSequenceNumber)
        await overlay.browser.directoryReads.task?.value
        #expect(overlay.upRow.parentFolder?.fileViewKey == tree.url("a/sub").fileViewKey)
        #expect(overlay.browser.directory?.fileViewKey == tree.url("a/sub/inside").fileViewKey)
        fixture.strip(0).draggingEnded(drag)
        #expect(controller.services.transfers.jobs.isEmpty)
    }

    @Test func aRetiredPreviewIgnoresSettingsWhileTheLiveBrowserStillReloads() async throws {
        let fixture = try Fixture(secondPane: nil)
        defer { fixture.close() }
        let controller = fixture.controller, target = controller.pane, tree = fixture.tree
        let source = try #require(controller.openPaneTab(at: tree.url("b")))
        try await fixture.prepareFileDrag()
        let drag = FileDrag(tree.url("b/one.txt"))
        defer { drag.draggingPasteboard.releaseGlobally() }
        try fixture.hover(drag, over: target)
        target.browser.springLoad(tree.url("a/sub"), drag: drag.draggingSequenceNumber)
        let preview = try #require(controller.tabFileDrag?.folders?.browser)
        await preview.directoryReads.task?.value
        fixture.strip(0).draggingEnded(drag)
        let retired = preview.directoryReads.generation, live = source.browser.directoryReads.generation
        controller.services.preferences.notifications.post(name: .prefsChanged, object: nil)
        #expect(preview.directoryReads.generation == retired && preview.directoryReads.task == nil)
        #expect(source.browser.directoryReads.generation > live)
        await fixture.loaded()
    }

    @Test func endingTheDragReleasesItsSessionAndTemporaryBrowser() async throws {
        let fixture = try Fixture(secondPane: nil)
        defer { fixture.close() }
        let controller = fixture.controller, target = controller.pane, tree = fixture.tree
        let source = try #require(controller.openPaneTab(at: tree.url("b")))
        try await fixture.prepareFileDrag()
        let drag = FileDrag(tree.url("b/one.txt"))
        defer { drag.draggingPasteboard.releaseGlobally() }
        weak var session: TabFileDrag?, overlay: TabDropFolders?, preview: BrowserViewController?
        try autoreleasepool {
            try fixture.hover(drag, over: target)
            target.browser.springLoad(tree.url("a/sub"), drag: drag.draggingSequenceNumber)
            session = controller.tabFileDrag
            overlay = session?.folders
            preview = overlay?.browser
        }
        try #require(preview != nil)
        await preview?.directoryReads.task?.value
        autoreleasepool { fixture.strip(0).draggingEnded(drag) }
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        #expect(session == nil && overlay == nil && preview == nil)
        #expect(controller.pane === source)
        #expect(controller.services.transfers.jobs.isEmpty)
    }

    @Test(arguments: [false, true])
    func aPromiseDeliveredAfterClosingOrRevisitingTheTargetCannotStartATransfer(close: Bool) async throws {
        let fixture = try Fixture(secondPane: nil)
        defer { fixture.close() }
        let controller = fixture.controller, target = controller.pane, tree = fixture.tree
        _ = try #require(controller.openPaneTab(at: tree.url("b")))
        try await fixture.prepareFileDrag()
        let before = tree.snapshot()
        let deliver = target.browser.promisedTransfer(into: tree.url("a"))
        if close { try #require(controller.closeTab(target)) }
        else {
            controller.go(.folder(tree.url("c")), in: target)
            controller.go(.folder(tree.url("a")), in: target)
        }
        deliver([tree.url("b/one.txt")])
        if let job = controller.services.transfers.jobs.first as? TransferJob { await job.finished() }
        #expect(controller.services.transfers.jobs.isEmpty && tree.snapshot() == before)
    }

    @Test func staleCallbacksCannotCancelTheParentRowsCurrentDrag() async throws {
        let fixture = try Fixture(secondPane: nil)
        defer { fixture.close() }
        let controller = fixture.controller, tree = fixture.tree, target = controller.pane
        _ = try #require(controller.openPaneTab(at: tree.url("b")))
        try await fixture.prepareFileDrag()
        let previous = FileDrag(tree.url("b/one.txt")), active = FileDrag(tree.url("b/two.txt"))
        defer {
            previous.draggingPasteboard.releaseGlobally()
            active.draggingPasteboard.releaseGlobally()
        }
        try fixture.hover(active, over: target)
        target.browser.springLoad(tree.url("a/sub"), drag: active.draggingSequenceNumber)
        let folders = try #require(controller.tabFileDrag?.folders)
        await folders.browser.directoryReads.task?.value
        let row = folders.upRow
        row.hover.delay = { nil }
        #expect(row.draggingEntered(active) == .copy)
        row.draggingExited(previous)
        row.draggingEnded(previous)
        #expect(!row.performDragOperation(previous))
        #expect(row.draggingUpdated(active) == .copy)
        fixture.strip(0).draggingEnded(active)
        #expect(controller.services.transfers.jobs.isEmpty)
    }

    @Test func lateExitAndDropFromAnotherDragCannotClearTheCurrentHover() async throws {
        let fixture = try Fixture(secondPane: nil)
        defer { fixture.close() }
        let controller = fixture.controller, tree = fixture.tree, target = controller.pane, strip = fixture.strip(0)
        let original = try #require(controller.openPaneTab(at: tree.url("b")))
        try await fixture.prepareFileDrag()
        let previous = FileDrag(tree.url("b/one.txt")), active = FileDrag(tree.url("b/two.txt"))
        defer {
            previous.draggingPasteboard.releaseGlobally()
            active.draggingPasteboard.releaseGlobally()
        }
        try fixture.point(previous, at: target)
        try fixture.point(active, at: target)
        #expect(strip.draggingEntered(previous) == .copy)
        #expect(strip.draggingEntered(active) == .copy)
        strip.draggingExited(previous)
        #expect(!strip.performDragOperation(previous))
        fixture.clock.advance(by: 0.5)
        #expect(strip.draggingUpdated(active) == .copy)
        #expect(controller.pane === target)
        strip.draggingEnded(active)
        #expect(controller.pane === original && controller.services.transfers.jobs.isEmpty)
    }

    @Test func leavingAndReturningToTheSameFolderInvalidatesTheDrop() async throws {
        let fixture = try Fixture(secondPane: nil)
        defer { fixture.close() }
        let controller = fixture.controller, tree = fixture.tree, target = controller.pane, strip = fixture.strip(0)
        _ = try #require(controller.openPaneTab(at: tree.url("b")))
        try await fixture.prepareFileDrag()
        let before = tree.snapshot(), drag = FileDrag(tree.url("b/one.txt"))
        defer { drag.draggingPasteboard.releaseGlobally() }
        try fixture.point(drag, at: target)
        #expect(strip.draggingEntered(drag) == .copy)
        controller.go(.folder(tree.url("c")), in: target)
        await fixture.loaded()
        controller.go(.folder(tree.url("a")), in: target)
        await fixture.loaded()
        #expect(!strip.performDragOperation(drag))
        await target.browser.fileDrops.settled()
        if let job = controller.services.transfers.jobs.first as? TransferJob { await job.finished() }
        #expect(controller.services.transfers.jobs.isEmpty && tree.snapshot() == before)
    }

    @Test(arguments: [false, true])
    func losingTheTargetTearsDownTheTemporaryBrowser(close: Bool) async throws {
        let fixture = try Fixture(secondPane: nil)
        defer { fixture.close() }
        let controller = fixture.controller, tree = fixture.tree, target = controller.pane
        let original = try #require(controller.openPaneTab(at: tree.url("b")))
        try await fixture.prepareFileDrag()
        let drag = FileDrag(tree.url("b/one.txt"))
        defer { drag.draggingPasteboard.releaseGlobally() }
        try fixture.hover(drag, over: target)
        let session = try #require(controller.tabFileDrag)
        target.browser.springLoad(tree.url("a/sub"), drag: drag.draggingSequenceNumber)
        weak let overlay = session.folders
        try #require(overlay != nil)
        if close { try #require(controller.closeTab(target)) }
        else { controller.go(.folder(tree.url("c")), in: target) }
        await fixture.loaded()
        #expect(session.folders == nil && overlay?.superview == nil)
        #expect(target.browser.tabFileDrag == nil)
        fixture.strip(0).draggingEnded(drag)
        #expect(controller.pane === (close ? original : target))
        #expect(controller.services.transfers.jobs.isEmpty)
    }

    @Test func aDismissedPreviewCannotOpenAFolderOverTheNextTabOrClimbItsPath() async throws {
        let fixture = try Fixture(secondPane: nil)
        defer { fixture.close() }
        let controller = fixture.controller, tree = fixture.tree, first = controller.pane
        try tree.add(["c/sub/"])
        let next = try #require(controller.openPaneTab(at: tree.url("c")))
        let original = try #require(controller.openPaneTab(at: tree.url("b")))
        try await fixture.prepareFileDrag()
        let drag = FileDrag(tree.url("b/one.txt"))
        defer { drag.draggingPasteboard.releaseGlobally() }
        try fixture.hover(drag, over: first)
        first.browser.springLoad(tree.url("a/sub"), drag: drag.draggingSequenceNumber)
        let previous = try #require(controller.tabFileDrag)
        let old = try #require(previous.folders)
        await old.browser.directoryReads.task?.value
        try fixture.hover(drag, over: next)
        #expect(old.superview == nil && old.browser.tabFileDrag == nil)
        old.browser.springLoad(tree.url("a"), drag: drag.draggingSequenceNumber)
        #expect(controller.tabFileDrag?.folders == nil)
        next.browser.springLoad(tree.url("c/sub"), drag: drag.draggingSequenceNumber)
        let active = try #require(controller.tabFileDrag?.folders)
        #expect(active.upRow.parentFolder?.fileViewKey == tree.url("c").fileViewKey)
        #expect(!old.upRow.performDragOperation(drag))
        #expect(previous.folders == nil && previous.receiver(for: drag.draggingSequenceNumber) == nil)
        fixture.strip(0).draggingEnded(drag)
        #expect(controller.pane === original && controller.services.transfers.jobs.isEmpty)
    }

    @Test func closingTheTargetCancelsAnUndecidedDrop() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let controller = fixture.controller, tree = fixture.tree, strip = fixture.strip(0)
        let target = controller.pane
        _ = try #require(controller.openPaneTab(at: tree.url("c")))
        try await fixture.prepareFileDrag()
        let before = tree.snapshot()
        let drag = FileDrag([tree.url("b/one.txt")], offering: [.move, .copy])
        defer { drag.draggingPasteboard.releaseGlobally() }
        try fixture.point(drag, at: target)
        #expect(strip.draggingEntered(drag) == .move)
        try #require(strip.performDragOperation(drag))
        try #require(controller.closeTab(target))
        await target.browser.fileDrops.settled()
        #expect(controller.services.transfers.jobs.isEmpty && tree.snapshot() == before)
    }
}
