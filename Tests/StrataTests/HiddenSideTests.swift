import AppKit
import Synchronization
import Testing
@testable import Strata
@testable import StrataFiles
@testable import StrataModel

/// Turning Dual Pane off keeps what the side it hides was, with the window; turning it on again brings that side back on
/// its edge, by the rules a session is restored by. A restore asked for and then taken back never lands.
@MainActor struct HiddenSideTests {
    @MainActor private final class Fixture {
        let tree: TestTree
        let windows = RecordingWindows()
        let environment: IndependentEnvironment
        var services: BrowserServices { environment.services }

        init(_ files: [String], share: (mountedAt: String, address: String)? = nil) throws {
            let tree = try TestTree(files)
            self.tree = tree
            let volumes = share.map { share in
                [Place(title: "Share", url: tree.url(share.mountedAt).lexicallyStandardized, symbol: "network", remountAddress: URL(string: share.address))]
            } ?? []
            environment = try IndependentEnvironment(directories: DirectoryReader { _, _, _ in [] }, windows: windows.boundary,
                                                     readPlaces: { _ in PlaceChecks.Snapshot(volumes: volumes) },
                                                     homeFolder: tree.url("home"))
            _ = NSApplication.shared
        }

        func url(_ path: String) -> URL { tree.url(path) }
        func path(_ path: String) -> String { tree.url(path).lexicallyStandardized.path }

        func open(_ folder: String, second: String? = nil) throws -> BrowserWindowController {
            try windows.open(url(folder), services: services, second: second.map(url))
        }

        func loaded() async {
            for owner in windows.opened {
                for pane in owner.allPanes { await pane.browser.directoryReads.task?.value }
            }
        }

        /// Plans with `answer` for whether a folder is there, each read held by `gate`.
        func planner(_ gate: Gate? = nil, answer: @escaping @Sendable (String) -> Bool = Workspaces.isThere) -> Workspaces {
            Workspaces(services: services, patience: .seconds(120), mounts: MountLookup { _ in false }) { path in
                gate?.pass()
                return answer(path)
            }
        }

        func close() { windows.detach() }
    }

    /// Holds every read of whether a folder is there until opened; after that every read goes through.
    nonisolated private final class Gate: Sendable {
        private let semaphore = DispatchSemaphore(value: 0)
        private let reads = Mutex(0)
        var asked: Bool { reads.withLock { $0 > 0 } }

        func pass() {
            reads.withLock { $0 += 1 }
            semaphore.wait()
            semaphore.signal()
        }

        func open() { semaphore.signal() }
    }

    private func until(_ condition: () -> Bool) async throws {
        var turns = 0
        while !condition() {
            turns += 1
            try #require(turns < 2_000, "What was waited for never came.")
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func paths(_ side: PaneSide) -> [String] { side.tabs.map { PathSpelling.short($0.location) } }

    private func shortPaths(_ fixture: Fixture, _ names: [String]) -> [String] {
        names.map { PathSpelling.short(fixture.url($0)) }
    }

    private func backPaths(_ pane: Pane) -> [String] {
        pane.history.back.map { destination in
            guard case .folder(let url) = destination else { return "" }
            return PathSpelling.short(url)
        }
    }

    private func hasFocus(_ pane: Pane, in owner: BrowserWindowController) -> Bool {
        (owner.window?.firstResponder as? NSView)?.isDescendant(of: pane.host.view) == true
    }

    /// A window with `a` on show on one side and `[b, c*]` on the side at `edge`, the other side focused, then Dual
    /// Pane turned off.
    private func hidingTwoTabs(_ fixture: Fixture, atEdge edge: Int = 1) async throws -> BrowserWindowController {
        let owner = try edge == 1 ? fixture.open("a", second: "b") : fixture.open("b", second: "a")
        try #require(owner.openPaneTab(at: fixture.url("c"), inSide: edge) != nil)
        #expect(owner.focusTab(owner.sides[1 - edge].pane))
        await fixture.loaded()
        owner.toggleDualPane(nil)
        try #require(!owner.isDualPane && owner.hiddenSide?.edge == edge)
        return owner
    }

    // MARK: - Bringing the side back

    @Test func dualPaneOffAndOnBringsTheSideBack() async throws {
        for edge in [1, 0] { try await bringsBack(edge: edge) }
    }

    private func bringsBack(edge: Int) async throws {
        let files = ["a/", "d/", "d/earlier/", "e/", "e/earlier/", "f/", "home/"]
        let fixture = try Fixture(files)
        defer { fixture.close() }
        fixture.environment.preferences.tabsInPanes = true
        let owner = try edge == 1 ? fixture.open("a", second: "d") : fixture.open("d", second: "a")
        let focused = owner.sides[1 - edge].pane
        weak var d: Pane?, e: Pane?, f: Pane?
        try autoreleasepool {
            d = owner.sides[edge].pane
            e = try #require(owner.openPaneTab(at: fixture.url("e"), inSide: edge))
            f = try #require(owner.openPaneTab(at: fixture.url("f"), inSide: edge))
        }
        await fixture.loaded()
        try autoreleasepool {
            let (tabD, tabE, tabF) = (try #require(d), try #require(e), try #require(f))
            tabD.browser.restoreMode(.list)
            tabE.browser.restoreMode(.grid)
            tabF.browser.restoreMode(.columns)
            tabD.history.back = [.folder(fixture.url("d/earlier"))]
            tabE.history.back = [.folder(fixture.url("e/earlier"))]
            #expect(owner.showTab(tabE) && owner.focusTab(focused))
            try #require(paths(owner.sides[edge]) == shortPaths(fixture, ["d", "e", "f"]) && owner.sides[edge].shown == 1)
            owner.toggleDualPane(nil)
        }
        #expect(!owner.isDualPane && owner.allPanes.count == 1 && owner.pane === focused)
        #expect(owner.split.panes.splitViewItems.count == 1)
        try await until { d == nil && e == nil && f == nil }

        owner.toggleDualPane(nil)
        await owner.hiddenSideRestore?.value
        await fixture.loaded()
        try #require(owner.sides.count == 2)
        let side = owner.sides[edge]
        #expect(paths(side) == shortPaths(fixture, ["d", "e", "f"]) && side.shown == 1)
        #expect(side.tabs.map(\.browser.mode) == [.list, .grid, .columns])
        #expect(side.tabs.map(backPaths) == [shortPaths(fixture, ["d/earlier"]), shortPaths(fixture, ["e/earlier"]), []])
        #expect(owner.sides[1 - edge].pane === focused && owner.pane === focused && hasFocus(focused, in: owner))
        #expect(owner.split.panes.splitViewItems.map(\.viewController).elementsEqual(owner.sides.map(\.container)) { $0 === $1 })
        #expect(owner.hiddenSide == nil)
        #expect(fixture.tree.snapshot() == files.sorted())
    }

    @Test func withoutARecordDualPaneOpensAtTheCurrentFolder() async throws {
        let files = ["a/", "b/", "c/", "home/"]
        let fixture = try Fixture(files)
        fixture.environment.preferences.tabsInPanes = false
        defer { fixture.close() }
        let owner = try fixture.open("a", second: "b")
        await fixture.loaded()
        owner.toggleDualPane(nil)
        #expect(!owner.isDualPane && owner.hiddenSide == nil)
        owner.go(.folder(fixture.url("c")), in: owner.pane)
        owner.toggleDualPane(nil)
        #expect(owner.hiddenSideRestore == nil && owner.sides.count == 2)
        #expect(paths(owner.sides[1]) == shortPaths(fixture, ["c"]) && owner.allPanes.count == 2)

        // A window that never had a second pane.
        let single = try fixture.open("a")
        single.toggleDualPane(nil)
        #expect(single.hiddenSideRestore == nil && single.hiddenSide == nil)
        #expect(paths(single.sides[1]) == shortPaths(fixture, ["a"]))
        await fixture.loaded()
        #expect(fixture.tree.snapshot() == files.sorted())
    }

    @Test func aSideWithTabsIsRememberedEvenWithTheSettingOff() async throws {
        let files = ["a/", "b/", "c/", "home/"]
        let fixture = try Fixture(files)
        defer { fixture.close() }
        fixture.environment.preferences.tabsInPanes = false
        let owner = try await hidingTwoTabs(fixture)
        owner.toggleDualPane(nil)
        await owner.hiddenSideRestore?.value
        try #require(owner.sides.count == 2)
        #expect(paths(owner.sides[1]) == shortPaths(fixture, ["b", "c"]) && owner.sides[1].shown == 1)
        await fixture.loaded()
        #expect(fixture.tree.snapshot() == files.sorted())
    }

    @Test func aFolderGoneMeanwhileFollowsTheRestoreRules() async throws {
        let fixture = try Fixture(["a/", "d/", "e/", "f/", "home/"])
        defer { fixture.close() }
        fixture.environment.preferences.tabsInPanes = true
        let owner = try fixture.open("a", second: "d")
        let e = try #require(owner.openPaneTab(at: fixture.url("e"), inSide: 1))
        try #require(owner.openPaneTab(at: fixture.url("f"), inSide: 1) != nil)
        #expect(owner.showTab(e) && owner.focusTab(owner.sides[0].pane))
        await fixture.loaded()
        owner.toggleDualPane(nil)
        try FileManager.default.removeItem(at: fixture.url("e"))
        fixture.services.workspaces = fixture.planner()
        owner.toggleDualPane(nil)
        await owner.hiddenSideRestore?.value
        try #require(owner.sides.count == 2)
        #expect(paths(owner.sides[1]) == shortPaths(fixture, ["d", "f"]) && owner.sides[1].shown == 1)
        #expect(owner.pane === owner.sides[0].pane)
        await fixture.loaded()
        #expect(fixture.tree.snapshot() == ["a/", "d/", "f/", "home/"])
    }

    @Test func aHiddenSideOnAShareWaitsInsteadOfGoingMissing() async throws {
        let files = ["a/", "mnt/", "mnt/Project/", "home/"]
        let address = "smb://nas.invalid/share"
        let fixture = try Fixture(files, share: ("mnt", address))
        defer { fixture.close() }
        fixture.environment.preferences.tabsInPanes = true
        fixture.services.places.refresh()
        await fixture.services.places.task?.value
        try #require(fixture.services.places.snapshot.volumes.count == 1)
        let mount = fixture.path("mnt"), project = fixture.path("mnt/Project")
        let owner = try fixture.open("a", second: "mnt/Project")
        #expect(owner.focusTab(owner.sides[0].pane))
        await fixture.loaded()
        owner.toggleDualPane(nil)
        #expect(owner.hiddenSide?.workspace.shares == [mount: address])

        // Unmounted while hidden: the folder and the share's mount point are no longer there.
        fixture.services.workspaces = fixture.planner { $0 != project && $0 != mount }
        owner.toggleDualPane(nil)
        await owner.hiddenSideRestore?.value
        try #require(owner.sides.count == 2)
        let restored = owner.panes[1]
        #expect(restored.waiting?.path == project && restored.waiting?.mountPoint == mount && restored.waiting?.address == address)
        #expect(PathSpelling.short(restored.location) == PathSpelling.short(Places.home))
        #expect(owner.waitingShares == [mount: address])
        #expect(Workspaces.workspace(named: "", of: [owner]).tabs == [[fixture.path("a"), project]])
        await fixture.loaded()
        #expect(fixture.tree.snapshot() == files.sorted())
    }

    // MARK: - Requests taken back

    @Test(.timeLimit(.minutes(3))) func aLateRestoreNeverWins() async throws {
        let files = ["a/", "b/", "c/", "other/", "home/"]
        let fixture = try Fixture(files)
        let gates = (0..<7).map { _ in Gate() }
        defer {
            gates.forEach { $0.open() }
            fixture.close()
        }

        // Closing the window takes the restore back.
        let closing = try await hidingTwoTabs(fixture)
        fixture.services.workspaces = fixture.planner(gates[0])
        closing.toggleDualPane(nil)
        let held = closing.hiddenSideRestore
        try await until { gates[0].asked }
        closing.window?.close()
        #expect(closing.isClosed)
        gates[0].open()
        await held?.value
        #expect(closing.sides.count == 1 && closing.allPanes.count == 1)

        // Turned off again before the plan arrives: it stays single pane, and the record is kept for next time.
        let owner = try await hidingTwoTabs(fixture)
        fixture.services.workspaces = fixture.planner(gates[1])
        owner.toggleDualPane(nil)
        let takenBack = owner.hiddenSideRestore
        try await until { gates[1].asked }
        owner.toggleDualPane(nil)
        #expect(owner.hiddenSideRestore == nil && !owner.isDualPane)
        gates[1].open()
        await takenBack?.value
        #expect(owner.sides.count == 1 && owner.allPanes.count == 1 && owner.hiddenSide != nil)

        // An explicit folder opens at once and the record goes; the held plan changes nothing.
        fixture.services.workspaces = fixture.planner(gates[2])
        owner.toggleDualPane(nil)
        let replaced = owner.hiddenSideRestore
        try await until { gates[2].asked }
        owner.toggleDualPane(at: fixture.url("other"))
        #expect(owner.sides.count == 2 && owner.hiddenSide == nil && owner.hiddenSideRestore == nil)
        #expect(paths(owner.sides[1]) == shortPaths(fixture, ["other"]))
        let opened = owner.allPanes
        gates[2].open()
        await replaced?.value
        #expect(owner.allPanes.count == 2 && zip(owner.allPanes, opened).allSatisfy { $0 === $1 })

        // Two restores one after the other, released in either order: only the second one lands. The first one's plan
        // would find `c` gone and show `b`.
        let gone = fixture.path("c")
        for (index, secondFirst) in [(3, false), (4, true)] {
            let window = try await hidingTwoTabs(fixture)
            let (first, second) = (gates[index], gates[index + 2])
            fixture.services.workspaces = fixture.planner(first) { $0 != gone }
            window.toggleDualPane(nil)
            let earlier = window.hiddenSideRestore
            try await until { first.asked }
            window.toggleDualPane(nil)
            fixture.services.workspaces = fixture.planner(second)
            window.toggleDualPane(nil)
            let later = window.hiddenSideRestore
            try await until { second.asked }
            for gate in secondFirst ? [second, first] : [first, second] { gate.open() }
            await earlier?.value
            await later?.value
            try #require(window.sides.count == 2)
            #expect(paths(window.sides[1]) == shortPaths(fixture, ["b", "c"]) && window.sides[1].shown == 1)
            #expect(window.allPanes.count == 3 && window.hiddenSide == nil)
        }
        await fixture.loaded()
        #expect(fixture.tree.snapshot() == files.sorted())
    }

    // MARK: - Saving

    @Test func theRecordIsNotSaved() async throws {
        let files = ["a/", "b/", "c/", "home/"]
        let fixture = try Fixture(files)
        defer { fixture.close() }
        fixture.environment.preferences.tabsInPanes = true
        let owner = try await hidingTwoTabs(fixture)
        try #require(owner.hiddenSide != nil)
        for includingNavigation in [false, true] {
            let saved = Workspaces.workspace(named: "Work", of: [owner], includingNavigation: includingNavigation)
            #expect(saved.tabs == [[fixture.path("a")]] && saved.paneTabs == nil)
        }
        fixture.services.windowSession.save()
        let stored = try #require(fixture.environment.defaults.data(forKey: "lastSession"))
        let session = try #require(SessionStorage.decode(stored))
        #expect(session.map(\.tabs) == [[[fixture.path("a")]]] && session.allSatisfy { $0.paneTabs == nil })
        #expect(fixture.tree.snapshot() == files.sorted())
    }
}
