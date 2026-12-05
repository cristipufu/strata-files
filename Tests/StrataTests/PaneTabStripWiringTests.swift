import AppKit
import Testing
@testable import Strata
@testable import StrataFiles
@testable import StrataModel

/// Each side shows its tabs above its files as soon as any side has two: a click shows and focuses a tab, its menu
/// opens, closes and moves tabs, and a tab moved to the other side is the same pane with everything it had.
@MainActor struct PaneTabStripWiringTests {
    private static let files = ["a/", "a/one.txt", "b/", "b/two.txt", "c/", "c/three.txt"]

    @MainActor private final class Fixture {
        let tree: TestTree
        let environment: IndependentEnvironment
        let controller: BrowserWindowController

        init(secondPane: String? = nil, addressBars: Bool = false, reads: DirectoryReader? = nil) throws {
            tree = try TestTree(PaneTabStripWiringTests.files)
            environment = try IndependentEnvironment(directories: reads)
            environment.services.preferences.dualPaneAddressBars = addressBars
            _ = NSApplication.shared
            controller = BrowserWindowController(location: tree.url("a"), secondPane: secondPane.map(tree.url),
                                                 services: environment.services)
            controller.split.splitView.autosaveName = nil
            controller.window?.setFrameAutosaveName("")
        }

        func url(_ path: String) -> URL { tree.url(path) }

        func loaded() async {
            for pane in controller.allPanes { await pane.browser.directoryReads.task?.value }
        }

        func strip(_ side: Int) -> PaneTabStrip { controller.sides[side].container.strip }

        func titles(_ side: Int) -> [String] { strip(side).items.map(\.title) }

        func hasFocus(_ pane: Pane) -> Bool {
            (controller.window?.firstResponder as? NSView)?.isDescendant(of: pane.host.view) == true
        }

        /// Lays the window out after the split view's own deferred placement of a second pane.
        func layout() async {
            await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
            controller.window?.contentView?.superview?.layoutSubtreeIfNeeded()
        }

        /// Window coordinates, which are never flipped: a larger y is higher.
        func top(of view: NSView) -> CGFloat { view.convert(view.bounds, to: nil).maxY }

        /// How far below the side's strip, or below the toolbar while the strip is hidden, its files start: the
        /// height of the title header or address bar between them, 0 without one.
        func headerHeight(_ side: Int) -> CGFloat {
            let container = controller.sides[side].container
            let bar = strip(side).isHidden ? container.view.convert(container.view.safeAreaRect, to: nil).maxY
                                           : strip(side).convert(strip(side).bounds, to: nil).minY
            return (bar - top(of: controller.sides[side].pane.host.browser.view)).rounded()
        }

        func focusIndicators(_ side: Int) -> [Bool] {
            descendants(of: strip(side)).filter { $0.accessibilityIdentifier() == "tab-indicator" }.map { !$0.isHidden }
        }

        private func descendants(of view: NSView) -> [NSView] {
            view.subviews + view.subviews.flatMap(descendants)
        }

        func menuTitles(for pane: Pane) -> [String] {
            menu(for: pane)?.items.map(\.title) ?? []
        }

        func menu(for pane: Pane) -> NSMenu? {
            guard let side = controller.side(of: pane) else { return nil }
            return strip(side).tabMenu?(ObjectIdentifier(pane))
        }

        func close() {
            controller.allPanes.forEach { $0.stopBackgroundWork() }
            controller.window?.contentViewController = nil
            controller.close()
        }
    }

    private func ids(_ panes: [Pane]) -> [ObjectIdentifier] { panes.map(ObjectIdentifier.init) }

    private func entry(_ url: URL) async throws -> FileEntry {
        try #require(await FileEntry.read(url))
    }

    // MARK: - Showing the strip

    @Test func oneTabShowsNoStripAndTwoShowTheirFolders() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let controller = fixture.controller
        await fixture.loaded()
        await fixture.layout()
        let side = controller.sides[0].container
        #expect(fixture.strip(0).isHidden && !controller.showsTabStrips)
        #expect(controller.pane.host.view.frame == side.view.bounds)
        try expectFilesBelowToolbar(controller.pane.host, in: side.view)

        let opened = try #require(controller.openPaneTab(at: fixture.url("b")))
        await fixture.loaded()
        await fixture.layout()
        #expect(!fixture.strip(0).isHidden && controller.showsTabStrips)
        #expect(fixture.titles(0) == ["a", "b"])
        let safeTop = side.view.convert(side.view.safeAreaRect, to: nil).maxY
        #expect(fixture.top(of: fixture.strip(0)).rounded() == safeTop.rounded())
        #expect(fixture.headerHeight(0) == 0, "The files start right below the strip.")
        try expectFilesBelowToolbar(opened.host, in: side.view)
        #expect(fixture.tree.snapshot() == Self.files)
    }

    @Test(arguments: [false, true])
    func bothStripsShowAndKeepTheFilesLevel(addressBars: Bool) async throws {
        let fixture = try Fixture(secondPane: "b", addressBars: addressBars)
        defer { fixture.close() }
        let controller = fixture.controller
        await fixture.loaded()
        try #require(controller.openPaneTab(at: fixture.url("c"), inSide: 0) != nil)
        await fixture.loaded()
        await fixture.layout()
        #expect(!fixture.strip(0).isHidden && !fixture.strip(1).isHidden)
        #expect(fixture.titles(0) == ["a", "c"] && fixture.titles(1) == ["b"])
        let left = controller.panes[0].host.browser.view, right = controller.panes[1].host.browser.view
        #expect(fixture.top(of: left).rounded() == fixture.top(of: right).rounded())
        #expect(fixture.top(of: fixture.strip(0)).rounded() == fixture.top(of: fixture.strip(1)).rounded())
        // The title header gives way to the strip; an address bar stays, below the strip.
        #expect(fixture.headerHeight(0) == (addressBars ? 30 : 0) && fixture.headerHeight(1) == (addressBars ? 30 : 0))
        for side in 0..<2 {
            let bar = controller.sides[side].pane.host.pathBar
            #expect(bar.isHiddenOrHasHiddenAncestor == !addressBars)
            if addressBars {
                #expect(bar.convert(bar.bounds, to: nil).maxY <= fixture.strip(side).convert(fixture.strip(side).bounds, to: nil).minY + 0.5)
            }
            try expectFilesBelowToolbar(controller.sides[side].pane.host, in: controller.sides[side].container.view)
        }
        #expect(fixture.tree.snapshot() == Self.files)
    }

    @Test func closingBackToOneTabHidesBothStripsAndRestoresTheHeaders() async throws {
        let fixture = try Fixture(secondPane: "b")
        defer { fixture.close() }
        let controller = fixture.controller
        await fixture.loaded()
        let opened = try #require(controller.openPaneTab(at: fixture.url("c"), inSide: 1))
        await fixture.loaded()
        await fixture.layout()
        #expect(fixture.headerHeight(0) == 0 && fixture.headerHeight(1) == 0)
        #expect(controller.closeTab(opened))
        await fixture.layout()
        #expect(fixture.strip(0).isHidden && fixture.strip(1).isHidden && !controller.showsTabStrips)
        #expect(fixture.headerHeight(0) == 30 && fixture.headerHeight(1) == 30)
        #expect(fixture.tree.snapshot() == Self.files)
    }

    @Test func theFocusedSidesStripCarriesTheFocus() async throws {
        let fixture = try Fixture(secondPane: "b")
        defer { fixture.close() }
        let controller = fixture.controller
        await fixture.loaded()
        try #require(controller.openPaneTab(at: fixture.url("c"), inSide: 0) != nil)
        await fixture.loaded()
        #expect(fixture.focusIndicators(0) == [false, true] && fixture.focusIndicators(1) == [false])
        controller.focusOtherPane(nil)
        #expect(controller.pane === controller.sides[1].pane)
        #expect(fixture.focusIndicators(0) == [false, false] && fixture.focusIndicators(1) == [true])
        #expect(fixture.tree.snapshot() == Self.files)
    }

    @Test func aBackgroundTabThatNavigatesRetitlesOnlyItsTab() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let controller = fixture.controller
        await fixture.loaded()
        let hidden = controller.pane
        try #require(controller.openPaneTab(at: fixture.url("b")) != nil)
        await fixture.loaded()
        let title = controller.window?.title
        #expect(fixture.titles(0) == ["a", "b"])
        controller.browser(hidden.browser, navigateTo: fixture.url("c"))
        await hidden.browser.directoryReads.task?.value
        #expect(fixture.titles(0) == ["c", "b"])
        #expect(controller.window?.title == title && title == "b")
        #expect(fixture.tree.snapshot() == Self.files)
    }

    // MARK: - Clicks and the menu

    @Test func selectingATabShowsItAndMovesTheFocusToItsSide() async throws {
        let fixture = try Fixture(secondPane: "b")
        defer { fixture.close() }
        let controller = fixture.controller
        await fixture.loaded()
        let left = controller.sides[0].pane, right = controller.sides[1].pane
        let other = try #require(controller.openPaneTab(at: fixture.url("c"), inSide: 1))
        await fixture.loaded()
        #expect(controller.focusTab(left))

        fixture.strip(1).onSelect?(ObjectIdentifier(right))
        #expect(controller.sides[1].pane === right && controller.pane === right && fixture.hasFocus(right))
        controller.focusOtherPane(nil)
        try #require(controller.pane === left && fixture.hasFocus(left))
        // The tab already on show on the other side takes the focus too.
        fixture.strip(1).onSelect?(ObjectIdentifier(right))
        #expect(controller.pane === right && fixture.hasFocus(right))

        controller.focusOtherPane(nil)
        fixture.strip(1).onClose?(ObjectIdentifier(other))
        #expect(ids(controller.sides[1].tabs) == ids([right]))
        #expect(controller.pane === left && fixture.hasFocus(left))
        #expect(fixture.tree.snapshot() == Self.files)
    }

    @Test func theNewButtonOpensATabInItsSideAndFocusesIt() async throws {
        let fixture = try Fixture(secondPane: "b")
        defer { fixture.close() }
        let controller = fixture.controller
        await fixture.loaded()
        let left = controller.sides[0].pane, right = controller.sides[1].pane
        try #require(controller.pane === left)

        fixture.strip(1).onNew?()
        await fixture.loaded()
        let opened = controller.sides[1].pane
        #expect(ids(controller.sides[1].tabs) == ids([right, opened]) && opened !== right)
        #expect(controller.pane === opened && fixture.hasFocus(opened))
        #expect(PathSpelling.short(opened.location) == PathSpelling.short(fixture.url("b")))
        #expect(ids(controller.sides[0].tabs) == ids([left]))
        #expect(fixture.tree.snapshot() == Self.files)
    }

    @Test func theTabsMenuOffersItsCommandsInOrder() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let controller = fixture.controller
        await fixture.loaded()
        let first = controller.pane
        let newTab = String(localized: "New Tab")
        let closeTab = String(localized: "Close Tab", comment: "Accessibility and menu: closes a pane's tab")
        let closeOthers = String(localized: "Close Other Tabs", comment: "Menu: closes every tab of a pane but this one")
        let move = String(localized: "Move Tab to Other Pane", comment: "Menu: moves a pane's tab to the other pane")

        #expect(fixture.menuTitles(for: first) == [newTab, closeTab, closeOthers])
        #expect(fixture.menu(for: first)?.items.map(\.isEnabled) == [true, false, false])

        controller.toggleDualPane(at: fixture.url("b"))
        await fixture.loaded()
        let right = controller.sides[1].pane
        #expect(fixture.menuTitles(for: right) == [newTab, closeTab, closeOthers, move])
        #expect(fixture.menu(for: right)?.items.map(\.isEnabled) == [true, false, false, false])

        let menu = try #require(fixture.menu(for: right))
        menu.performActionForItem(at: 0)
        await fixture.loaded()
        try #require(controller.sides[1].tabs.count == 2)
        let opened = controller.sides[1].pane
        #expect(PathSpelling.short(opened.location) == PathSpelling.short(fixture.url("b")))
        #expect(fixture.menu(for: right)?.items.map(\.isEnabled) == [true, true, true, true])

        try #require(fixture.menu(for: right)).performActionForItem(at: 3)
        #expect(ids(controller.sides[0].tabs) == ids([first, right]) && ids(controller.sides[1].tabs) == ids([opened]))
        #expect(controller.pane === right && fixture.hasFocus(right))

        try #require(fixture.menu(for: right)).performActionForItem(at: 2)
        #expect(ids(controller.sides[0].tabs) == ids([right]))

        try #require(fixture.menu(for: opened)).performActionForItem(at: 0)
        try #require(controller.sides[1].tabs.count == 2)
        let third = controller.sides[1].pane
        try #require(fixture.menu(for: third)).performActionForItem(at: 1)
        #expect(ids(controller.sides[1].tabs) == ids([opened]))
        #expect(fixture.tree.snapshot() == Self.files)
    }

    // MARK: - Moving, reordering and closing others

    @Test func movingTheShownTabTakesTheSamePaneToTheOtherSide() async throws {
        let fixture = try Fixture(secondPane: "c")
        defer { fixture.close() }
        let controller = fixture.controller
        await fixture.loaded()
        let first = controller.sides[0].pane, right = controller.sides[1].pane
        let moved = try #require(controller.openPaneTab(at: fixture.url("b"), inSide: 0))
        let last = try #require(controller.openPaneTab(at: fixture.url("a"), inSide: 0))
        await fixture.loaded()
        #expect(controller.showTab(moved))
        moved.browser.select([fixture.url("b/two.txt")])
        let revision = moved.navigationRevision, browser = moved.browser

        #expect(controller.moveTab(moved, toSide: 1))
        #expect(ids(controller.sides[0].tabs) == ids([first, last]) && controller.sides[0].pane === last)
        #expect(ids(controller.sides[1].tabs) == ids([right, moved]) && controller.sides[1].pane === moved)
        #expect(controller.pane === moved && fixture.hasFocus(moved))
        #expect(moved.browser === browser && moved.navigationRevision == revision)
        #expect(moved.browser.selectedURLs == [fixture.url("b/two.txt")])
        #expect(moved.host.view.isDescendant(of: controller.sides[1].container.view))
        #expect(fixture.titles(0) == ["a", "a"] && fixture.titles(1) == ["c", "b"])
        #expect(fixture.tree.snapshot() == Self.files)
    }

    @Test func movingABackgroundTabKeepsTheTabTheSourceShows() async throws {
        let fixture = try Fixture(secondPane: "c")
        defer { fixture.close() }
        let controller = fixture.controller
        await fixture.loaded()
        let background = controller.sides[0].pane, right = controller.sides[1].pane
        let shown = try #require(controller.openPaneTab(at: fixture.url("b"), inSide: 0))
        await fixture.loaded()

        #expect(controller.moveTab(background, toSide: 1, at: 0))
        #expect(ids(controller.sides[0].tabs) == ids([shown]) && controller.sides[0].pane === shown)
        #expect(ids(controller.sides[1].tabs) == ids([background, right]) && controller.sides[1].pane === background)
        #expect(controller.pane === background && fixture.hasFocus(background))
        #expect(fixture.tree.snapshot() == Self.files)
    }

    @Test func aSidesOnlyTabIsNeverMoved() async throws {
        let fixture = try Fixture(secondPane: "c")
        defer { fixture.close() }
        let controller = fixture.controller
        await fixture.loaded()
        let left = controller.sides[0].pane, right = controller.sides[1].pane
        #expect(!controller.moveTab(right, toSide: 0))
        #expect(!controller.moveTab(left, toSide: 1))
        #expect(ids(controller.sides[0].tabs) == ids([left]) && ids(controller.sides[1].tabs) == ids([right]))
        #expect(controller.pane === left)
        // Nor onto its own side or a side that isn't there.
        let other = try #require(controller.openPaneTab(at: fixture.url("b"), inSide: 0))
        #expect(!controller.moveTab(other, toSide: 0) && !controller.moveTab(other, toSide: 2))
        #expect(ids(controller.sides[0].tabs) == ids([left, other]) && ids(controller.sides[1].tabs) == ids([right]))
        #expect(fixture.tree.snapshot() == Self.files)
    }

    @Test func reorderingKeepsTheTabOnShow() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let controller = fixture.controller
        await fixture.loaded()
        let first = controller.pane
        let second = try #require(controller.openPaneTab(at: fixture.url("b")))
        let third = try #require(controller.openPaneTab(at: fixture.url("c")))
        await fixture.loaded()
        #expect(controller.reorderTab(third, to: 0))
        #expect(ids(controller.sides[0].tabs) == ids([third, first, second]) && controller.sides[0].pane === third)
        #expect(controller.reorderTab(first, to: 2))
        #expect(ids(controller.sides[0].tabs) == ids([third, second, first]) && controller.sides[0].pane === third)
        #expect(fixture.titles(0) == ["c", "b", "a"] && controller.pane === third)
        #expect(!controller.reorderTab(first, to: 3))
        #expect(fixture.tree.snapshot() == Self.files)
    }

    @Test func closingTheOtherTabsLeavesThatTabAndStopsTheRest() async throws {
        let reads = ControlledDirectoryReads()
        let fixture = try Fixture(reads: reads.reader)
        defer { reads.stop(); fixture.close() }
        let controller = fixture.controller
        let kept = controller.pane
        try await reads.request(for: fixture.url("a")).finish(.success([try await entry(fixture.url("a/one.txt"))]))
        await kept.browser.directoryReads.task?.value
        let others = [try #require(controller.openPaneTab(at: fixture.url("b"))),
                      try #require(controller.openPaneTab(at: fixture.url("c")))]
        for folder in ["b", "c"] { _ = try await reads.request(for: fixture.url(folder)) }
        let held = others.compactMap(\.browser.directoryReads.task)
        try #require(held.count == 2 && !held.contains { $0.isCancelled })

        controller.closeOtherTabs(than: kept)
        #expect(ids(controller.sides[0].tabs) == ids([kept]) && controller.pane === kept && fixture.hasFocus(kept))
        #expect(held.allSatisfy { $0.isCancelled })
        #expect(fixture.strip(0).isHidden && kept.browser.topLevelEntries.map(\.name) == ["one.txt"])
        #expect(fixture.tree.snapshot() == Self.files)
    }

    @Test func nothingMovesWhileARenameWaitsForItsAnswer() async throws {
        let fixture = try Fixture(secondPane: "c")
        defer { fixture.close() }
        let controller = fixture.controller
        await fixture.loaded()
        let first = controller.sides[0].pane, right = controller.sides[1].pane
        let second = try #require(controller.openPaneTab(at: fixture.url("b"), inSide: 0))
        await fixture.loaded()
        var answer: ((String) -> Void)?
        second.browser.renameItem(fixture.url("b/two.txt"), to: "two.md") { _, _, _, commit in answer = commit }
        try #require(answer != nil && !controller.canChangeTabs)
        #expect(!controller.moveTab(second, toSide: 1))
        #expect(!controller.reorderTab(second, to: 0))
        controller.closeOtherTabs(than: first)
        #expect(ids(controller.sides[0].tabs) == ids([first, second]) && controller.sides[0].pane === second)
        #expect(ids(controller.sides[1].tabs) == ids([right]) && controller.pane === second)
        answer = nil
        #expect(fixture.tree.snapshot() == Self.files)
    }
}
