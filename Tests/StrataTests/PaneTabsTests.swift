import AppKit
import Synchronization
import Testing
@testable import Strata
@testable import StrataFiles
@testable import StrataModel

/// Each side of a window holds tabs, one on show: opening one joins the focused side, showing one keeps what the
/// hidden one had, closing one stops it, and nothing changes while a rename waits for its answer.
@MainActor struct PaneTabsTests {
    private static let files = ["a/", "a/one.txt", "a/sub/", "a/sub/deep.txt", "b/", "b/two.txt"]

    @MainActor private final class Fixture {
        let tree: TestTree
        let windows = RecordingWindows()
        let environment: IndependentEnvironment
        let controller: BrowserWindowController

        init(secondPane: String? = nil, reads: DirectoryReader? = nil,
             folderSizes: @escaping FolderSizer.Reader = FolderSizer.measureFolder) throws {
            tree = try TestTree(PaneTabsTests.files)
            environment = try IndependentEnvironment(directories: reads, windows: windows.boundary, folderSizes: folderSizes,
                                                     homeFolder: tree.root)
            _ = NSApplication.shared
            controller = BrowserWindowController(location: tree.url("a"), secondPane: secondPane.map(tree.url),
                                                 services: environment.services)
            controller.split.splitView.autosaveName = nil
            controller.window?.setFrameAutosaveName("")
        }

        func loaded() async {
            for pane in controller.allPanes { await pane.browser.directoryReads.task?.value }
        }

        func url(_ path: String) -> URL { tree.url(path) }

        func hasFocus(_ pane: Pane) -> Bool {
            (controller.window?.firstResponder as? NSView)?.isDescendant(of: pane.host.view) == true
        }

        /// The browser a file command sent to the window reaches: the first one up the responder chain.
        var commandTarget: BrowserViewController? {
            var responder = controller.window?.firstResponder
            while let current = responder {
                if let browser = current as? BrowserViewController { return browser }
                responder = current.nextResponder
            }
            return nil
        }

        func trashPlan() async -> [URL] {
            guard let target = commandTarget else { return [] }
            return await Deletion.plan(target.selectedURLs, copies: environment.services.copies).candidates
        }

        func close() {
            controller.allPanes.forEach { $0.stopBackgroundWork() }
            controller.window?.contentViewController = nil
            controller.close()
        }
    }

    private func until(_ condition: () -> Bool) async throws {
        var turns = 0
        while !condition() {
            turns += 1
            try #require(turns < 2_000, "What was waited for never came.")
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func entry(_ url: URL) async throws -> FileEntry {
        try #require(await FileEntry.read(url))
    }

    private func columnPanes(in view: NSView) -> [ColumnPane] {
        view.subviews.flatMap { child in (child as? ColumnPane).map { [$0] } ?? columnPanes(in: child) }
    }

    @Test func aNewTabJoinsTheFocusedSideAndIsShown() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let controller = fixture.controller
        await fixture.loaded()
        let first = controller.pane
        let opened = try #require(controller.openPaneTab(at: fixture.url("b")))
        await opened.browser.directoryReads.task?.value
        #expect(controller.panes.count == 1 && controller.allPanes.count == 2)
        #expect(controller.pane === opened && controller.panes[0] === opened)
        #expect(PathSpelling.short(controller.pane.location) == PathSpelling.short(fixture.url("b")))
        #expect(controller.sides[0].shown == 1 && controller.sides[0].tabs[0] === first)
        #expect(fixture.hasFocus(opened) && !controller.isDualPane)
        #expect(controller.browser.topLevelEntries.map(\.name) == ["two.txt"])
        #expect(fixture.windows.opened.isEmpty)
        #expect(fixture.tree.snapshot() == Self.files)
    }

    @Test(arguments: [BrowserViewMode.list, .columns, .treemap, .gallery])
    func aBackgroundTabKeepsItsStateAndRevision(_ mode: BrowserViewMode) async throws {
        let walks = Mutex([String]())
        let fixture = try Fixture(folderSizes: { path, _ in
            walks.withLock { $0.append(path) }
            return FolderSize(bytes: 10, files: 1)
        })
        defer { FolderSizer.invalidate(fixture.url("a/sub")); fixture.close() }
        let controller = fixture.controller
        await fixture.loaded()
        let tab = controller.pane, browser = tab.browser
        // A visit and a step back, so the tab has history.
        controller.navigate(to: fixture.url("a/sub"))
        await browser.directoryReads.task?.value
        controller.navigate(to: fixture.url("a"))
        await browser.directoryReads.task?.value
        try #require(tab.history.back.count == 2)
        browser.setMode(mode, remember: false)
        let one = fixture.url("a/one.txt"), sub = fixture.url("a/sub"), deep = fixture.url("a/sub/deep.txt")
        var expanded: FileNode?
        switch mode {
        case .list:
            let node = try #require(browser.node(for: sub))
            browser.outlineView.expandItem(node)
            try await until { node.children != nil }
            browser.select([one])
            expanded = node
        case .columns:
            browser.columns.select([sub], scroll: false)
            let deeper = try #require(columnPanes(in: browser.columns.view).first { PathSpelling.short($0.folder) == PathSpelling.short(sub) })
            await deeper.directoryReads.task?.value
            browser.columns.select([deep], scroll: false)
            try #require(tab.columnLocation.map(PathSpelling.short) == PathSpelling.short(sub))
        case .treemap:
            try await until { !browser.sizer.hasPending && !walks.withLock { $0 }.isEmpty }
            browser.select([sub])
        case .gallery:
            browser.select([one])
            try #require(browser.galleryController?.previewed?.url == one)
        case .grid:
            break
        }
        let selection = browser.selectedURLs, history = tab.history.back, columnLocation = tab.columnLocation
        let revision = tab.navigationRevision, browserRevision = browser.navigationRevision
        let mapped = browser.treemapController?.items, walked = walks.withLock { $0 }
        try #require(!selection.isEmpty)

        let other = try #require(controller.openPaneTab(at: fixture.url("b")))
        await other.browser.directoryReads.task?.value
        if mode == .gallery {
            // What AppKit does when the view leaves a window on screen.
            browser.galleryController?.viewDidDisappear()
            try #require(browser.galleryController?.previewed == nil)
        }
        #expect(controller.showTab(tab))

        #expect(controller.pane === tab && controller.sides[0].shown == 0 && fixture.hasFocus(tab))
        #expect(browser.selectedURLs == selection && browser.mode == mode)
        #expect(tab.history.back == history && tab.columnLocation == columnLocation)
        #expect(tab.navigationRevision == revision && browser.navigationRevision == browserRevision)
        switch mode {
        case .list: #expect(expanded.map { browser.outlineView.isItemExpanded($0) } == true)
        case .columns: #expect(browser.columns.activeDirectory.map(PathSpelling.short) == PathSpelling.short(sub))
        case .treemap:
            #expect(browser.treemapController?.items == mapped && mapped?.isEmpty == false)
            // The other tab measures its own folder; this one measures nothing again.
            let other = PathSpelling.short(fixture.url("b"))
            #expect(walks.withLock { $0 }.filter { PathSpelling.short(URL(fileURLWithPath: $0)) != other } == walked)
            #expect(!browser.sizer.hasPending)
        case .gallery: #expect(browser.galleryController?.previewed?.url == one)
        case .grid: break
        }
        #expect(fixture.tree.snapshot() == Self.files)
    }

    @Test func showingATabKeepsTheFocusAndFocusingItMovesIt() async throws {
        let fixture = try Fixture(secondPane: "b")
        defer { fixture.close() }
        let controller = fixture.controller
        await fixture.loaded()
        let left = controller.panes[0], first = controller.panes[1]
        let second = try #require(controller.openPaneTab(at: fixture.url("a/sub"), inSide: 1))
        await second.browser.directoryReads.task?.value
        second.browser.select([fixture.url("a/sub/deep.txt")])
        #expect(controller.focusTab(left))
        #expect(controller.showTab(first))
        left.browser.select([fixture.url("a/one.txt")])
        try #require(controller.sides[1].tabs.count == 2 && controller.sides[1].pane === first && controller.pane === left)
        try #require(controller.window?.firstResponder === left.browser.focusView)

        #expect(controller.showTab(second))
        #expect(controller.sides[1].pane === second && controller.panes[1] === second)
        #expect(controller.pane === left && controller.window?.firstResponder === left.browser.focusView)
        #expect(await fixture.trashPlan() == [fixture.url("a/one.txt")])

        #expect(controller.focusTab(second))
        #expect(controller.pane === second && controller.window?.firstResponder === second.browser.focusView)
        #expect(await fixture.trashPlan() == [fixture.url("a/sub/deep.txt")])

        // The tab on show on the other side.
        #expect(controller.focusTab(left))
        #expect(controller.pane === left && fixture.hasFocus(left))

        #expect(controller.closeTab(second))
        #expect(controller.sides[1].tabs.map(ObjectIdentifier.init) == [ObjectIdentifier(first)])
        #expect(controller.sides[1].pane === first && controller.pane === left && fixture.hasFocus(left))
        #expect(fixture.tree.snapshot() == Self.files)
    }

    @Test func aRefusedChangeLeavesEverythingAsItWas() async throws {
        let fixture = try Fixture(secondPane: "b")
        defer { fixture.close() }
        let controller = fixture.controller
        await fixture.loaded()
        let left = controller.pane
        let hidden = try #require(controller.openPaneTab(at: fixture.url("a/sub")))
        await hidden.browser.directoryReads.task?.value
        #expect(controller.focusTab(left))
        let browser = left.browser
        var answer: ((String) -> Void)?
        browser.confirmRename = { _, _, _, commit in answer = commit }
        browser.beginRename(fixture.url("a/one.txt"))
        let field = try #require(browser.inlineRename.field)
        try #require(field.currentEditor() != nil)
        field.stringValue = "one.md"

        let order = { controller.sides.map { ($0.tabs.map(ObjectIdentifier.init), $0.shown) } }
        let before = order(), count = controller.allPanes.count
        let reads = controller.allPanes.map(\.browser.directoryReads.task)
        let revisions = controller.allPanes.map(\.navigationRevision)
        #expect(controller.openPaneTab(at: fixture.url("b")) == nil)
        #expect(answer != nil && browser.renameConfirmationPending)
        #expect(!controller.showTab(hidden))
        #expect(!controller.focusTab(hidden))
        #expect(!controller.closeTab(left))
        #expect(!controller.closeTab(hidden))
        #expect(order().elementsEqual(before) { $0.0 == $1.0 && $0.1 == $1.1 })
        #expect(controller.allPanes.count == count && controller.pane === left)
        #expect(controller.allPanes.map(\.browser.directoryReads.task) == reads)
        #expect(controller.allPanes.map(\.navigationRevision) == revisions)
        #expect(fixture.tree.snapshot() == Self.files)
        withExtendedLifetime(answer) {}
    }

    @Test func closingTheShownTabShowsItsRightNeighbourElseItsLeft() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let controller = fixture.controller
        await fixture.loaded()
        let first = controller.pane
        let third = try #require(controller.openPaneTab(at: fixture.url("b")))
        #expect(controller.showTab(first))
        let middle = try #require(controller.openPaneTab(at: fixture.url("a/sub")))
        await fixture.loaded()
        try #require(controller.sides[0].tabs.map(ObjectIdentifier.init) == [first, middle, third].map(ObjectIdentifier.init))
        try #require(controller.sides[0].shown == 1)

        #expect(controller.closeTab(middle))
        #expect(controller.sides[0].tabs.map(ObjectIdentifier.init) == [first, third].map(ObjectIdentifier.init))
        #expect(controller.sides[0].pane === third && controller.pane === third && fixture.hasFocus(third))
        #expect(controller.closeTab(third))
        #expect(controller.sides[0].tabs.map(ObjectIdentifier.init) == [ObjectIdentifier(first)])
        #expect(controller.pane === first && fixture.hasFocus(first))
        #expect(first.host.view.superview === controller.sides[0].container.view)
        #expect(fixture.tree.snapshot() == Self.files)
    }

    @Test func aSidesOnlyTabCannotBeClosed() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let controller = fixture.controller
        await fixture.loaded()
        let only = controller.pane, location = only.location
        #expect(!controller.closeTab(only))
        #expect(controller.allPanes.count == 1 && controller.pane === only && only.location == location)
        #expect(only.browser.topLevelEntries.map(\.name).sorted() == ["one.txt", "sub"])
        #expect(fixture.tree.snapshot() == Self.files)
    }

    @Test func aClosedTabsLateReadChangesNothing() async throws {
        let reads = ControlledDirectoryReads()
        let fixture = try Fixture(reads: reads.reader)
        defer { reads.stop(); fixture.close() }
        let controller = fixture.controller
        let a = controller.pane
        try await reads.request(for: fixture.url("a")).finish(.success([try await entry(fixture.url("a/one.txt"))]))
        await a.browser.directoryReads.task?.value
        let title = controller.window?.title
        weak var closedPane: Pane?, closedBrowser: BrowserViewController?
        var task: Task<Void, Never>?
        try autoreleasepool {
            let b = try #require(controller.openPaneTab(at: fixture.url("b")))
            closedPane = b
            closedBrowser = b.browser
            task = b.browser.directoryReads.task
        }
        let held = try await reads.request(for: fixture.url("b"))
        autoreleasepool {
            #expect(closedPane.map { controller.closeTab($0) } == true)
        }
        held.finish(.success([try await entry(fixture.url("b/two.txt"))]))
        await task?.value
        task = nil
        #expect(closedPane == nil && closedBrowser == nil)
        #expect(controller.pane === a && controller.allPanes.count == 1 && controller.window?.title == title)
        #expect(a.browser.topLevelEntries.map(\.name) == ["one.txt"])
        #expect(fixture.tree.snapshot() == Self.files)
    }

    /// Keep only identities. Retaining an observer here would prevent the teardown under test.
    private nonisolated final class ViewNotifications: NotificationCenter, @unchecked Sendable {
        private let observers = Mutex<Set<ObjectIdentifier>>([])
        var registered: Set<ObjectIdentifier> { observers.withLock { $0 } }

        override func addObserver(_ observer: Any, selector: Selector, name: Notification.Name?, object: Any?) {
            observers.withLock { _ = $0.insert(ObjectIdentifier(observer as AnyObject)) }
            super.addObserver(observer, selector: selector, name: name, object: object)
        }

        override func removeObserver(_ observer: Any) {
            observers.withLock { _ = $0.remove(ObjectIdentifier(observer as AnyObject)) }
            super.removeObserver(observer)
        }
    }

    @Test func discardedViewsUnregisterEvenWhenTheyNeverJoinedAWindow() throws {
        _ = NSApplication.shared
        let notifications = ViewNotifications()
        let environment = try IndependentEnvironment(preferences: Prefs.isolated(notifications: notifications))
        defer { withExtendedLifetime(environment) {} }
        let services = environment.services
        let views = try autoreleasepool {
            let browser = BrowserViewController(services: services)
            let sidebar = SidebarViewController(services: services)
            let bar = PathBar(preferences: services.preferences, places: services.places, index: services.index,
                              copies: services.copies, names: services.folderNames, clipboard: services.clipboard)
            _ = browser.view
            _ = sidebar.view
            let tree = try #require(sidebar.children.first { $0 is FolderTreeController })
            let ids = Set([browser, sidebar, bar, tree].map { ObjectIdentifier($0) })
            try #require(ids.isSubset(of: notifications.registered))
            return ids
        }
        #expect(views.isDisjoint(with: notifications.registered))
    }

    @Test func closingATabOrWindowWithdrawsItsQueuedFolderSizes() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let controller = fixture.controller, first = controller.pane
        let second = try #require(controller.openPaneTab(at: fixture.url("b")))
        await fixture.loaded()
        var updates: [URL] = []
        let observer = BrowserContentObserver { browser in
            if let folder = browser.directory { updates.append(folder) }
        }
        defer { withExtendedLifetime(observer) {} }
        first.browser.delegate = observer
        second.browser.delegate = observer
        let firstSize = try #require(first.browser.sizer.onUpdate)
        let secondSize = try #require(second.browser.sizer.onUpdate)
        firstSize(first.location)
        secondSize(second.location)
        try #require(controller.closeTab(first))
        updates.removeAll()
        first.browser.tellOfSizesArrived()
        second.browser.tellOfSizesArrived()
        #expect(updates == [second.location])

        secondSize(second.location)
        controller.close()
        updates.removeAll()
        second.browser.tellOfSizesArrived()
        #expect(updates.isEmpty)
    }

    @Test func revisitingAFolderDoesNotPublishSizesFromItsPreviousVisit() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        await fixture.loaded()
        let browser = fixture.controller.browser, original = fixture.url("a")
        var updates = 0
        let observer = BrowserContentObserver { _ in updates += 1 }
        defer { withExtendedLifetime(observer) {} }
        browser.delegate = observer
        let arrived = try #require(browser.sizer.onUpdate)
        arrived(original)
        browser.load(fixture.url("b"))
        browser.load(original)
        let before = updates
        browser.tellOfSizesArrived()
        #expect(updates == before)
        arrived(original)
        browser.tellOfSizesArrived()
        #expect(updates == before + 1)
    }

    @Test func closedTabsAndWindowsStopUpdatingTheirPathBars() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let controller = fixture.controller, preferences = controller.services.preferences
        let closed = controller.pane, current = try #require(controller.openPaneTab(at: fixture.url("b")))
        await fixture.loaded()
        try #require(controller.closeTab(closed))
        let retired = try #require(closed.host.pathBar.crumbButtons.last)
        let live = try #require(current.host.pathBar.crumbButtons.last)
        preferences.cloudRootCrumbs.toggle()
        #expect(closed.host.pathBar.crumbButtons.last === retired)
        #expect(current.host.pathBar.crumbButtons.last !== live)

        controller.close()
        let toolbar = try #require(controller.pathBar.crumbButtons.last)
        let tab = try #require(current.host.pathBar.crumbButtons.last)
        preferences.cloudRootCrumbs.toggle()
        #expect(controller.pathBar.crumbButtons.last === toolbar)
        #expect(current.host.pathBar.crumbButtons.last === tab)
    }

    @Test func closingAWindowStopsItsTreeEvenIfTheSidebarIsRetained() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let controller = fixture.controller, preferences = controller.services.preferences
        await fixture.loaded()
        let sidebar = controller.split.sidebar
        let tree = try #require(sidebar.children.compactMap { $0 as? FolderTreeController }.first)
        preferences.sidebarShowsTree = true
        try #require(tree.isActive)
        controller.close()
        #expect(!tree.isActive)
        preferences.sidebarShowsTree = false
        preferences.sidebarShowsTree = true
        #expect(!tree.isActive)
        #expect(fixture.tree.snapshot() == Self.files)
    }

    @Test func closingTheWindowStopsEveryTabAndKeepsNone() async throws {
        let reads = ControlledDirectoryReads()
        defer { reads.stop() }
        var fixture: Fixture? = try autoreleasepool { try Fixture(secondPane: "b", reads: reads.reader) }
        let tree = try #require(fixture?.tree)
        var panes: [() -> Pane?] = []
        try autoreleasepool {
            let controller = try #require(fixture?.controller)
            let third = try #require(controller.openPaneTab(at: tree.url("a/sub"), inSide: 1))
            try #require(controller.allPanes.count == 3 && controller.sides.count == 2 && controller.sides[1].pane === third)
            for pane in controller.allPanes {
                weak let weakPane = pane
                panes.append { weakPane }
            }
        }
        var held: [ControlledDirectoryReads.Request] = []
        for folder in ["a", "b", "a/sub"] { held.append(try await reads.request(for: tree.url(folder))) }
        var tasks = fixture?.controller.allPanes.compactMap(\.browser.directoryReads.task) ?? []
        autoreleasepool {
            fixture?.controller.close()
            #expect(fixture?.controller.isClosed == true)
        }
        let late = try await entry(tree.url("b/two.txt"))
        for request in held { request.finish(.success([late])) }
        for task in tasks { await task.value }
        #expect(fixture?.controller.allPanes.allSatisfy { $0.browser.topLevelEntries.isEmpty } == true)
        autoreleasepool {
            fixture?.controller.window?.contentViewController = nil
            fixture = nil
        }
        tasks.removeAll()
        held.removeAll()
        #expect(panes.allSatisfy { $0() == nil })
        #expect(tree.snapshot() == Self.files)
    }

    @Test func closingTheSecondPaneStopsEveryTabOfThatSide() async throws {
        let reads = ControlledDirectoryReads()
        let fixture = try Fixture(secondPane: "b", reads: reads.reader)
        defer { reads.stop(); fixture.close() }
        let controller = fixture.controller
        let left = controller.pane, right = controller.panes[1]
        try await reads.request(for: fixture.url("a")).finish(.success([try await entry(fixture.url("a/one.txt"))]))
        await left.browser.directoryReads.task?.value
        let other = try #require(controller.openPaneTab(at: fixture.url("a/sub"), inSide: 1))
        for folder in ["b", "a/sub"] { _ = try await reads.request(for: fixture.url(folder)) }
        #expect(controller.focusTab(left))
        let held = [right, other].compactMap(\.browser.directoryReads.task)
        try #require(held.count == 2 && !held.contains { $0.isCancelled })
        controller.toggleDualPane(nil)
        #expect(controller.allPanes.count == 1 && controller.sides.count == 1 && controller.pane === left)
        #expect(!controller.isDualPane && controller.split.panes.splitViewItems.count == 1)
        #expect(held.allSatisfy { $0.isCancelled })
        #expect(left.browser.topLevelEntries.map(\.name) == ["one.txt"])
        #expect(fixture.tree.snapshot() == Self.files)
    }

    @Test func tabsDoNotChangeWhileASheetIsAttached() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let controller = fixture.controller
        await fixture.loaded()
        let first = controller.pane
        let second = try #require(controller.openPaneTab(at: fixture.url("b")))
        await second.browser.directoryReads.task?.value
        // The confirmation stands in for its sheet: a window on screen is what AppKit needs to attach a real one.
        var answer: ((String) -> Void)?
        second.browser.renameItem(fixture.url("b/two.txt"), to: "two.md") { _, _, _, commit in answer = commit }
        try #require(answer != nil && !controller.canChangeTabs)
        #expect(!controller.showTab(first))
        #expect(!controller.closeTab(first))
        #expect(controller.openPaneTab(at: fixture.url("a")) == nil)
        #expect(controller.allPanes.count == 2 && controller.sides[0].pane === second)
        answer = nil
        #expect(controller.canChangeTabs && controller.showTab(first) && controller.sides[0].pane === first)
        fixture.close()
        #expect(!controller.canChangeTabs && !controller.showTab(second) && controller.openPaneTab(at: fixture.url("a")) == nil)
        #expect(fixture.tree.snapshot() == Self.files)
    }
}
