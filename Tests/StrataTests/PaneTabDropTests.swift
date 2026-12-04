import AppKit
import Testing
@testable import Strata
@testable import StrataFiles
@testable import StrataModel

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

        init() throws {
            tree = try TestTree(["a/", "b/", "b/one.txt", "c/", "a/sub/"])
            environment = try IndependentEnvironment()
            _ = NSApplication.shared
            controller = BrowserWindowController(location: tree.url("a"), secondPane: tree.url("b"),
                                                 services: environment.services)
            controller.split.splitView.autosaveName = nil
            controller.window?.setFrameAutosaveName("")
        }

        func loaded() async {
            for pane in controller.allPanes { await pane.browser.directoryReads.task?.value }
        }

        func strip(_ side: Int) -> PaneTabStrip { controller.sides[side].container.strip }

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

    @Test func theStripWritesOnlyTheWindowsTokenAndAcceptsOnlyATabDrag() async throws {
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
        #expect(strip.draggingEntered(files) == [])
        #expect(!strip.performDragOperation(files))
        #expect(strip.draggingEntered(fixture.drag(carrying: token)) == .move)
        #expect(strip.registeredDraggedTypes == [.paneTab])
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
}
