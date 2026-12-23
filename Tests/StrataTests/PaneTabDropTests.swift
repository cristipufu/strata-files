import AppKit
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
                side.container.strip.dragTime = { [clock] in clock.now().timeIntervalSince1970 }
                side.container.strip.springDelay = { 0.5 }
            }
        }

        func point(_ drag: FileDrag, at tab: Pane) throws {
            let side = try #require(controller.side(of: tab))
            let strip = strip(side)
            let frame = try #require(strip.tabFrame(ObjectIdentifier(tab)))
            drag.draggingLocation = strip.convert(NSPoint(x: frame.midX, y: frame.midY), to: nil)
        }

        func drag(carrying token: String?) -> FileDrag {
            let drag = FileDrag([])
            if let token { drag.draggingPasteboard.setString(token, forType: .paneTab) }
            return drag
        }

        func order() -> [[ObjectIdentifier]] {
            controller.sides.map { $0.tabs.map(ObjectIdentifier.init) }
        }

        func close() {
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
        strip.springDelay = { nil }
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
        _ = try #require(controller.openPaneTab(at: tree.url("b")))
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
