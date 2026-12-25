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

        func showGalleryOnRight() throws -> GalleryViewController {
            let browser = controller.panes[1].browser, file = url("b/two.txt")
            browser.setMode(.gallery, remember: false)
            browser.select([file])
            let gallery = try #require(browser.galleryController)
            try #require(gallery.previewed?.url == file)
            try #require(controller.focusTab(controller.panes[0]))
            return gallery
        }

        /// AppKit calls observers synchronously between removing the moving side and inserting it again.
        func onRemoval(_ action: @escaping @MainActor (BrowserWindowController) -> Void) -> NSKeyValueObservation {
            let removed: @MainActor @Sendable () -> Void = { [weak controller] in
                guard let controller, controller.split.panes.splitViewItems.count == 1 else { return }
                action(controller)
            }
            return controller.split.panes.observe(\.splitViewItems) { _, _ in
                MainActor.assumeIsolated { removed() }
            }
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

    @Test func stackedPanesKeepBothFileViewsUsableAtTheMinimumWindowSize() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let controller = fixture.controller, window = try #require(controller.window)
        let top = controller.panes[0], bottom = controller.panes[1]
        _ = try #require(controller.openPaneTab(at: fixture.url("c"), inSide: 0))
        await fixture.loaded()
        try #require(controller.showTab(top) && controller.focusTab(bottom))
        controller.toggleStackedPanes(nil)
        window.setFrame(NSRect(origin: window.frame.origin, size: window.minSize), display: false)
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        func frame(_ pane: Pane) -> NSRect {
            let view = pane.browser.view
            return view.convert(view.bounds, to: nil)
        }
        for mode in BrowserViewMode.ordered {
            for pane in controller.panes { pane.browser.setMode(mode, remember: false) }
            window.contentView?.superview?.layoutSubtreeIfNeeded()
            let upper = frame(top), lower = frame(bottom)
            #expect(upper.minY > lower.maxY && upper.minX == lower.minX && upper.width == lower.width, "\(mode)")
            #expect(upper.height > 50 && lower.height > 50 && abs(upper.height - lower.height) <= 1, "\(mode): \(upper), \(lower)")
        }
        try #require(controller.focusTab(bottom))
        controller.swapPanes(nil)
        window.contentView?.superview?.layoutSubtreeIfNeeded()
        #expect(frame(bottom).minY > frame(top).maxY && controller.pane === bottom && fixture.hasFocus(bottom))
        #expect(controller.paneFolders?.left == bottom.location && controller.paneFolders?.right == top.location)
        #expect(controller.sides.map(names) == [["b"], ["a", "c"]])
        controller.toggleStackedPanes(nil)
        window.contentView?.superview?.layoutSubtreeIfNeeded()
        #expect(frame(bottom).maxX < frame(top).minX)
        #expect(window.frame.size == window.minSize)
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
        let gallery = try fixture.showGalleryOnRight()
        // What AppKit does when the view leaves a window on screen.
        gallery.viewDidDisappear()
        try #require(gallery.previewed == nil)
        controller.swapPanes(nil)
        #expect(gallery.previewed?.url == fixture.url("b/two.txt"))
        #expect(fixture.tree.snapshot() == Self.files)
    }

    @Test func aNestedSwapKeepsCompareInTheVisibleOrder() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        await fixture.loaded()
        let controller = fixture.controller
        let before = try #require(controller.paneFolders)
        var removals = 0
        let observation = fixture.onRemoval { window in
            removals += 1
            #expect(!window.validateMenuItem(StrataCommand.swapPanes.menuItem()))
            #expect(!window.validateMenuItem(StrataCommand.toggleDualPane.menuItem()))
            #expect(!window.validateMenuItem(StrataCommand.paneLayout(stacked: true).menuItem()))
            window.services.preferences.stackedPanes = true
            #expect(!window.split.panes.isStacked)
            #expect(!window.validateMenuItem(StrataCommand.compareWithOtherPane.menuItem()))
            window.swapPanes(nil)
        }
        controller.swapPanes(nil)
        observation.invalidate()

        #expect(removals == 1)
        #expect(controller.split.panes.isStacked)
        #expect(fixture.showsSidesInOrder)
        let after = try #require(controller.paneFolders)
        #expect(after.left == before.right && after.right == before.left)
        #expect(valid(in: controller) && controller.validateMenuItem(StrataCommand.compareWithOtherPane.menuItem()))
        controller.swapPanes(nil)
        #expect(controller.paneFolders?.left == before.left && fixture.showsSidesInOrder)
        #expect(fixture.tree.snapshot() == Self.files)
    }

    @Test func aSwapDuringHidingCannotReplaceTheSurvivingPane() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        await fixture.loaded()
        let controller = fixture.controller, focused = controller.pane
        let observation = fixture.onRemoval { window in
            window.focusOtherPane(nil)
            window.swapPanes(nil)
        }
        controller.toggleDualPane(nil)
        observation.invalidate()

        #expect(controller.pane === focused && controller.panes.first === focused)
        #expect(!controller.isDualPane && fixture.showsSidesInOrder)
        #expect(fixture.tree.snapshot() == Self.files)
    }

    @Test func closingDuringASwapDoesNotRestartTheGalleryPreview() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        await fixture.loaded()
        let controller = fixture.controller
        let gallery = try fixture.showGalleryOnRight()
        let original = controller.panes
        let observation = fixture.onRemoval { $0.close() }
        controller.swapPanes(nil)
        observation.invalidate()

        #expect(controller.isClosed)
        #expect(controller.panes.elementsEqual(original) { $0 === $1 })
        #expect(gallery.previewed == nil)
        #expect(fixture.tree.snapshot() == Self.files)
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

    @Test func aRefusedMoveLeavesTheWindowsOrderAlone() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        await fixture.loaded()
        let controller = fixture.controller, original = controller.panes
        let right = controller.sides[1].container
        controller.split.panes.remove(right)
        controller.swapPanes(nil)
        #expect(controller.panes.elementsEqual(original) { $0 === $1 })
        controller.split.panes.add(right)
        #expect(fixture.showsSidesInOrder)
        #expect(fixture.tree.snapshot() == Self.files)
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

    @Test func retainedSwapCommandsReleaseTheClosedWindowAndBothPanes() async throws {
        weak var window: BrowserWindowController?
        weak var left: Pane?
        weak var right: Pane?
        let command: PaletteItem, button: NSToolbarItem
        do {
            let fixture = try Fixture()
            defer { fixture.close() }
            await fixture.loaded()
            let controller = fixture.controller
            window = controller
            left = controller.panes[0]
            right = controller.panes[1]
            command = try #require(controller.commandItems().first { $0.commandID == StrataCommand.swapPanes.id })
            let toolbar = try #require(controller.window?.toolbar)
            toolbar.itemIdentifiers = [BrowserToolbar.identifier(.swapPanes)]
            button = try #require(toolbar.items.first)
            try #require(button.target === controller)
            command.run()
            #expect(controller.panes.first === right)
            controller.performToolbarCommand(button)
            #expect(controller.panes.first === left)
            controller.close()
            command.run()
            #expect(controller.panes.first === left)
            #expect(fixture.tree.snapshot() == Self.files)
        }
        // Let AppKit finish closing the native window while both commands are still held.
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        command.run()
        #expect(button.target == nil)
        let released = window == nil && left == nil && right == nil
        #expect(released)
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
