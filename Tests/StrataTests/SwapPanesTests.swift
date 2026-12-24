import AppKit
import Testing
@testable import Strata
@testable import StrataFiles
@testable import StrataModel

/// Swap Panes trades the window's sides and nothing else: each keeps its tabs, view, selection and history, the focus
/// stays with its pane, and no file changes. It waits while the window waits for an answer.
@MainActor struct SwapPanesTests {
    private static let files = ["a/", "a/one.txt", "b/", "b/two.txt", "c/", "c/three.txt"]

    @MainActor private final class Fixture {
        let tree: TestTree
        let windows = RecordingWindows()
        let environment: IndependentEnvironment
        let controller: BrowserWindowController

        init(secondPane: String? = "b") throws {
            tree = try TestTree(SwapPanesTests.files)
            environment = try IndependentEnvironment(windows: windows.boundary)
            _ = NSApplication.shared
            controller = try windows.open(tree.url("a"), services: environment.services, second: secondPane.map(tree.url))
            controller.window?.setFrameAutosaveName("")
        }

        func url(_ path: String) -> URL { tree.url(path) }

        func loaded() async {
            for pane in controller.allPanes { await pane.browser.directoryReads.task?.value }
        }

        func hasFocus(_ pane: Pane) -> Bool {
            (controller.window?.firstResponder as? NSView)?.isDescendant(of: pane.host.view) == true
        }

        /// Whether the split view shows the sides in the window's own order.
        var showsSidesInOrder: Bool {
            let split = controller.split.panes
            return split.splitViewItems.map(\.viewController).elementsEqual(controller.sides.map(\.container)) { $0 === $1 }
                && split.splitView.arrangedSubviews.elementsEqual(controller.sides.map(\.container.view)) { $1.isDescendant(of: $0) }
        }

        func close() { windows.detach() }
    }

    private func names(_ side: PaneSide) -> [String] { side.tabs.map(\.location.lastPathComponent) }

    private func offered(by controller: BrowserWindowController) -> Bool {
        controller.commandItems().contains { $0.commandID == StrataCommand.swapPanes.id }
    }

    private func valid(in controller: BrowserWindowController) -> Bool {
        controller.validateMenuItem(StrataCommand.swapPanes.menuItem())
    }

    @Test(arguments: [0, 1]) func theSidesTradePlacesWithAllTheyHave(focusedSide: Int) async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let controller = fixture.controller
        await fixture.loaded()
        let a = controller.sides[0].pane, b = controller.sides[1].pane
        let c = try #require(controller.openPaneTab(at: fixture.url("c"), inSide: 1))
        await fixture.loaded()
        #expect(controller.showTab(b))
        a.browser.setMode(.columns, remember: false)
        b.browser.setMode(.list, remember: false)
        a.browser.select([fixture.url("a/one.txt")])
        b.browser.select([fixture.url("b/two.txt")])
        b.history.back = [.folder(fixture.url("c"))]
        let focused = focusedSide == 0 ? a : b
        #expect(controller.focusTab(focused))
        let revisions = [a, b, c].map(\.navigationRevision)
        #expect(valid(in: controller) && offered(by: controller))

        controller.swapPanes(nil)

        #expect(controller.sides.map(names) == [["b", "c"], ["a"]] && controller.sides.map(\.shown) == [0, 0])
        #expect(controller.panes.elementsEqual([b, a]) { $0 === $1 } && fixture.showsSidesInOrder)
        #expect(controller.pane === focused && fixture.hasFocus(focused), "The focus stays with its pane.")
        #expect([a, b].map(\.browser.mode) == [.columns, .list])
        #expect(a.browser.selectedURLs == [fixture.url("a/one.txt")] && b.browser.selectedURLs == [fixture.url("b/two.txt")])
        #expect(b.history.back.count == 1 && [a, b, c].map(\.navigationRevision) == revisions, "Nothing is read again.")

        // The strips still act on their own sides.
        let opened = try #require(controller.openPaneTab(at: fixture.url("c"), inSide: 1))
        #expect(controller.sides.map(names) == [["b", "c"], ["a", "c"]] && controller.pane === opened)
        #expect(controller.closeTab(opened) && controller.focusTab(focused))

        controller.swapPanes(nil)
        #expect(controller.sides.map(names) == [["a"], ["b", "c"]] && fixture.showsSidesInOrder && fixture.hasFocus(focused))
        #expect(fixture.tree.snapshot() == Self.files)
    }

    /// Compare and Sync name the panes by their side, and a session saves them left then right.
    @Test func whatIsLeftAndRightFollowsTheSwap() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let controller = fixture.controller
        await fixture.loaded()
        let before = try #require(controller.paneFolders)
        controller.swapPanes(nil)
        let after = try #require(controller.paneFolders)
        #expect(after.left == before.right && after.right == before.left)

        let snapshot = try #require(controller.snapshot.last)
        #expect(URL(filePath: snapshot).lastPathComponent == "a")
    }

    @Test func aGalleryKeepsItsPreviewOnTheOtherSide() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let controller = fixture.controller
        await fixture.loaded()
        let gallery = controller.sides[1].pane.browser, two = fixture.url("b/two.txt")
        gallery.setMode(.gallery, remember: false)
        gallery.select([two])
        try #require(gallery.galleryController?.previewed?.url == two)
        #expect(controller.focusTab(controller.sides[0].pane))
        // What AppKit does when the view leaves a window on screen.
        gallery.galleryController?.viewDidDisappear()
        try #require(gallery.galleryController?.previewed == nil)
        controller.swapPanes(nil)
        #expect(gallery.galleryController?.previewed?.url == two)
    }

    @Test func dualPaneOffAndOnBringsASwappedSideBackWhereItWas() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let controller = fixture.controller
        fixture.environment.preferences.tabsInPanes = true
        await fixture.loaded()
        #expect(controller.focusTab(controller.sides[0].pane))
        controller.swapPanes(nil)
        controller.toggleDualPane(nil)
        #expect(controller.sides.map(names) == [["a"]] && controller.hiddenSide?.edge == 0)
        controller.toggleDualPane(nil)
        await controller.hiddenSideRestore?.value
        await fixture.loaded()
        #expect(controller.sides.map(names) == [["b"], ["a"]] && fixture.showsSidesInOrder)
    }

    @Test func aSinglePaneHasNothingToSwap() async throws {
        let fixture = try Fixture(secondPane: nil)
        defer { fixture.close() }
        let controller = fixture.controller, pane = controller.pane
        await fixture.loaded()
        #expect(!valid(in: controller) && !offered(by: controller))
        controller.swapPanes(nil)
        #expect(controller.sides.count == 1 && controller.pane === pane && fixture.showsSidesInOrder)
    }

    @Test func nothingIsSwappedWhileARenameWaitsForItsAnswer() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let controller = fixture.controller
        await fixture.loaded()
        // The confirmation stands in for its sheet: a window on screen is what AppKit needs to attach a real one.
        var answer: ((String) -> Void)?
        controller.sides[1].pane.browser.renameItem(fixture.url("b/two.txt"), to: "two.md") { _, _, _, commit in answer = commit }
        try #require(answer != nil)
        #expect(!valid(in: controller) && !offered(by: controller))
        controller.swapPanes(nil)
        #expect(controller.sides.map(names) == [["a"], ["b"]] && fixture.showsSidesInOrder)
        answer = nil
        #expect(valid(in: controller))
        controller.swapPanes(nil)
        #expect(controller.sides.map(names) == [["b"], ["a"]])
        #expect(fixture.tree.snapshot() == Self.files)
    }
}
