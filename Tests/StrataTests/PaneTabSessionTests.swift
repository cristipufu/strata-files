import AppKit
import Synchronization
import Testing
@testable import Strata
@testable import StrataConnections
@testable import StrataFiles
@testable import StrataModel

/// The automatic session and named workspaces keep each side's tabs, and bring them back: in order, with the tab on
/// show, views and (in the session) history; a tab whose folder can't be shown yet waits for it, addressed by the tab
/// itself.
@MainActor struct PaneTabSessionTests {
    @MainActor private final class Fixture {
        let tree: TestTree
        let windows = RecordingWindows()
        let environment: IndependentEnvironment
        var services: BrowserServices { environment.services }

        init(_ files: [String], reads: DirectoryReader? = DirectoryReader { _, _, _ in [] },
             connector: RemoteConnector = RemoteConnector { _, _ in throw RemoteError.unknownServer }) throws {
            tree = try TestTree(files)
            environment = try IndependentEnvironment(directories: reads, windows: windows.boundary,
                                                     homeFolder: tree.url("home"), connector: connector)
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

        func close() { windows.detach() }
    }

    private func until(_ condition: () -> Bool) async throws {
        var turns = 0
        while !condition() {
            turns += 1
            try #require(turns < 2_000, "What was waited for never came.")
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func shows(_ pane: Pane, _ url: URL) -> Bool {
        guard case .folder(let folder) = pane.destination else { return false }
        return PathSpelling.short(folder) == PathSpelling.short(url)
    }

    private func paths(_ side: PaneSide) -> [String] { side.tabs.map { PathSpelling.short($0.location) } }

    /// Left `[a, b*, c]`, right `[d*, e]`, focus on the right.
    private func threeAndTwo(_ fixture: Fixture) async throws -> BrowserWindowController {
        let owner = try fixture.open("a", second: "d")
        let b = try #require(owner.openPaneTab(at: fixture.url("b"), inSide: 0))
        try #require(owner.openPaneTab(at: fixture.url("c"), inSide: 0) != nil)
        #expect(owner.showTab(b))
        try #require(owner.openPaneTab(at: fixture.url("e"), inSide: 1) != nil)
        await fixture.loaded()
        #expect(owner.showTab(owner.sides[1].tabs[0]))
        return owner
    }

    // MARK: - The session

    @Test func aLargeRestoredFolderFinishesInTheBackgroundBeforeItsListIsShown() async throws {
        let names = (0..<1_510).map { String(format: "item-%04d.txt", $0) }
        let files = ["shown/", "large/", "home/"] + names.map { "large/" + $0 }
        let fixture = try Fixture(files, reads: nil)
        defer { fixture.close() }
        fixture.services.preferences.showHidden = true
        let background = SavedPaneTab(path: fixture.path("large"), mode: BrowserViewMode.list.rawValue)
        let saved = Workspace(name: "", tabs: [[fixture.path("shown")]], paneTabs: [[SavedPaneTabs(after: [background])]])
        let session = try #require(SessionStorage.encode([saved]))
        fixture.environment.defaults.set(session, forKey: "lastSession")
        await fixture.services.windowSession.reopen(at: fixture.url("home"))?.value
        let owner = try #require(fixture.windows.opened.first)
        let shown = owner.pane
        let tab = try #require(owner.allPanes.first { $0 !== shown })
        let browser = tab.browser
        await fixture.loaded()
        #expect(owner.pane === shown && !owner.isOnShow(tab))
        #expect(!browser.isViewLoaded && browser.outlineView.dataSource == nil)
        #expect(browser.isLoaded && !browser.loading.hasPartialListing && browser.loadError == nil)
        #expect(browser.topLevelEntries.map(\.name) == names)
        let generation = browser.generation

        try #require(owner.showTab(tab))
        let outline = browser.outlineView
        try #require(outline.dataSource === browser && outline.numberOfRows == names.count)
        let native = (0..<outline.numberOfRows).compactMap { outline.item(atRow: $0) as? FileNode }
        #expect(native.elementsEqual(browser.rows, by: { $0 === $1 }))
        browser.view.layoutSubtreeIfNeeded()
        #expect(outline.rowView(atRow: 0, makeIfNecessary: true) != nil)
        browser.select([fixture.url("large/" + names[767])])
        try #require(owner.showTab(shown))
        try #require(owner.showTab(tab))
        #expect(browser.selectedEntries.map(\.name) == [names[767]])
        #expect(browser.generation == generation && browser.directoryReads.task == nil)
        #expect(fixture.environment.defaults.data(forKey: "lastSession") == session)
        #expect(fixture.tree.snapshot() == files.sorted())
    }

    @Test(arguments: BrowserViewMode.allCases)
    func aRestoredTabBuildsItsSavedPresentationOnFirstDisplay(_ mode: BrowserViewMode) async throws {
        let files = ["shown/", "saved/", "saved/a.txt", "saved/b.txt", "home/"]
        let fixture = try Fixture(files, reads: nil)
        defer { fixture.close() }
        let saved = SavedPaneTab(path: fixture.path("saved"), mode: mode.rawValue)
        let workspace = Workspace(name: "", tabs: [[fixture.path("shown")]], paneTabs: [[SavedPaneTabs(after: [saved])]])
        let plan = WorkspacePlan(workspace, exists: { _ in true })
        let owner = try #require(fixture.services.workspaces.openWindows(plan, name: "").first)
        let tab = try #require(owner.allPanes.first { $0 !== owner.pane })
        let browser = tab.browser
        let requested = fixture.url("saved/b.txt")
        browser.pending.selection = [requested]
        await fixture.loaded()
        #expect(browser.isLoaded && browser.itemCount == 2 && browser.effectiveMode == mode)
        try #require(!browser.isViewLoaded && browser.presentations.cached.isEmpty)
        let generation = browser.generation

        try #require(owner.showTab(tab))
        #expect(tab.host.children.count == 1 && browser.parent === tab.host)
        #expect(browser.isViewLoaded && browser.effectiveMode == mode)
        #expect(browser.presentations.cached.count == (mode == .list ? 0 : 1))
        #expect(owner.window?.firstResponder === browser.focusView)
        #expect(browser.selectedURLs == [requested] && browser.pending.selection == nil)
        #expect(browser.generation == generation && browser.directoryReads.task == nil)
        #expect(fixture.tree.snapshot() == files.sorted())
    }

    @Test func firstSelectionCanUpdateTheHostWhileItsBrowserLoads() throws {
        let fixture = try Fixture(["a.txt", "home/"])
        let entry = try #require(FileEntry(url: fixture.url("a.txt")))
        let browser = BrowserViewController(services: fixture.services)
        let host = PaneHostViewController(browser: browser)
        defer { browser.stopBackgroundWork(); fixture.close() }
        browser.pending.selection = [entry.url]
        browser.apply([entry], preservingState: false)
        let observer = BrowserContentObserver { _ in }
        observer.onSelection = { browser in
            // Calling the setters before the host has its root would reenter loadView and add the same child twice.
            guard host.isViewLoaded else { Issue.record("The host is still waiting for its own view"); return }
            host.setHeader(visible: true, title: "Folder", symbol: "folder", active: true)
            host.setStatus(browser.footer)
        }
        browser.delegate = observer
        withExtendedLifetime(observer) { host.loadViewIfNeeded() }
        browser.delegate = nil
        try #require(host.showsHeader && host.children.count == 1 && browser.parent === host)
        host.view.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        host.view.layoutSubtreeIfNeeded()
        let inset = browser.view.frame
        host.setHeader(visible: false, title: "", symbol: "folder", active: true)
        host.setStatus(nil)
        host.view.layoutSubtreeIfNeeded()
        #expect(inset.height > 0 && inset.minY > browser.view.frame.minY && inset.maxY < browser.view.frame.maxY)
        #expect(browser.selectedURLs == [entry.url])
        #expect(fixture.tree.snapshot() == ["a.txt", "home/"])
    }

    @Test(arguments: BrowserViewMode.allCases, [false, true])
    func closingARestoredTabReleasesItsBrowserWhileTheReaderIsStillWaiting(_ mode: BrowserViewMode, showFirst: Bool) async throws {
        let reads = ControlledDirectoryBatches()
        let fixture = try Fixture(["shown/", "large/first", "large/last", "home/"], reads: reads.reader)
        defer { fixture.close(); reads.stop() }
        let saved = Workspace(name: "", tabs: [[fixture.path("shown")]], paneTabs: [[
            SavedPaneTabs(before: [SavedPaneTab(path: fixture.path("large"), mode: mode.rawValue)])
        ]])
        let plan = WorkspacePlan(saved, exists: { _ in true })
        let owner = try #require(fixture.services.workspaces.openWindows(plan, name: "").first)
        let shown = owner.pane
        let active = try #require(shown.browser.directoryReads.task)
        var tab = owner.allPanes.first { $0 !== shown }
        weak let pane = tab
        weak let host = tab?.host
        weak let browser = tab?.browser
        weak let outline = browser?.outlineView
        weak var presentation: NSViewController?
        let background = try #require(browser?.directoryReads.task)
        var started = reads.started.makeAsyncIterator()
        #expect(await started.next() == 0)
        #expect(await started.next() == 1)
        let held = try #require(reads.requests.first { $0.folder.path == fixture.path("large") })
        let visible = try #require(reads.requests.first { $0.folder.path == fixture.path("shown") })
        let first = try #require(FileEntry(url: fixture.url("large/first")))
        let last = try #require(FileEntry(url: fixture.url("large/last")))
        try await held.send([first])
        #expect(browser?.effectiveMode == mode && browser?.isViewLoaded == false && browser?.loading.hasPartialListing == true)

        try autoreleasepool {
            let closing = try #require(tab)
            if showFirst {
                try #require(owner.showTab(closing))
                presentation = closing.browser.activeView
                #expect((presentation == nil) == (mode == .list))
            }
            try #require(owner.closeTab(closing))
            #expect(background.isCancelled && browser?.watching.folder == nil)
            tab = nil
        }
        try await until { pane == nil && host == nil && browser == nil && outline == nil && presentation == nil }
        try await held.send([last], complete: true)
        held.finish()
        await background.value
        try await visible.send([], complete: true)
        visible.finish()
        await active.value
        #expect(!active.isCancelled && owner.pane === shown && shown.browser.isLoaded)
        #expect(shown.browser.topLevelEntries.isEmpty && shown.browser.loadError == nil)
        #expect(fixture.tree.snapshot() == ["home/", "large/", "large/first", "large/last", "shown/"])
    }

    @Test func aSessionBringsBackEachPanesTabs() async throws {
        let files = ["a/", "a/one.txt", "b/", "c/", "c/earlier/", "d/", "e/", "home/"]
        let fixture = try Fixture(files)
        defer { fixture.close() }
        let owner = try await threeAndTwo(fixture)
        let (a, b, c) = (owner.sides[0].tabs[0], owner.sides[0].tabs[1], owner.sides[0].tabs[2])
        let (d, e) = (owner.sides[1].tabs[0], owner.sides[1].tabs[1])
        a.browser.restoreMode(.list)
        b.browser.restoreMode(.grid)
        c.browser.restoreMode(.columns)
        d.browser.restoreMode(.gallery)
        e.browser.restoreMode(.grid)
        c.history.back = [.folder(fixture.url("c/earlier"))]
        owner.go(.search("one", scope: fixture.url("a")), in: e)
        await e.search.task?.value
        #expect(owner.focusTab(d))
        let expected = Workspaces.workspace(named: "", of: [owner], includingNavigation: true)
        fixture.services.windowSession.save()
        let stored = try #require(fixture.environment.defaults.data(forKey: "lastSession"))
        fixture.close()

        // A new session reads what was stored: snapshot → encode → preferences → decode → plan → open.
        fixture.services.windowSession = WindowSession(services: fixture.services)
        await fixture.services.windowSession.reopen(at: fixture.url("home"))?.value
        let restored = try #require(fixture.windows.opened.first)
        await fixture.loaded()
        #expect(paths(restored.sides[0]) == ["a", "b", "c"].map { PathSpelling.short(fixture.url($0)) })
        #expect(paths(restored.sides[1]) == ["d", "e"].map { PathSpelling.short(fixture.url($0)) })
        #expect(restored.sides.map(\.shown) == [1, 0])
        #expect(restored.pane === restored.panes[1])
        #expect(restored.snapshotModes == expected.modes?[0])
        #expect(restored.snapshotPaneTabs(includingNavigation: true) == expected.paneTabs?[0])
        #expect(restored.sides[0].tabs.map(\.browser.mode) == [.list, .grid, .columns])
        let earlier = restored.sides[0].tabs[2].history.back
        guard earlier.count == 1, case .folder(let back) = earlier[0] else { Issue.record("No Back history"); return }
        #expect(PathSpelling.short(back) == PathSpelling.short(fixture.url("c/earlier")))

        // The search waits for its tab to be shown, and runs then.
        let results = restored.sides[1].tabs[1]
        guard case .search("one", let scope?) = results.deferred else { Issue.record("No search waits"); return }
        #expect(PathSpelling.short(scope) == PathSpelling.short(fixture.url("a")))
        #expect(results.search.latest == 0 && shows(results, fixture.url("e")))
        // Its tab names the search it waits for, not the folder it stands in meanwhile.
        let searchTitle = try #require(ResultsTitle(.search("one", scope: scope)))
        #expect(results.title.text == searchTitle.window && results.title.symbol == searchTitle.symbol)
        #expect(restored.sides[1].container.strip.items.map(\.title).last == searchTitle.window)
        #expect(restored.showTab(results))
        #expect(results.search.latest == 1 && results.deferred == nil)
        if case .search("one", _) = results.destination {} else { Issue.record("The search didn't run") }
        await results.search.task?.value
        #expect(fixture.environment.defaults.data(forKey: "lastSession") == stored)
        #expect(fixture.tree.snapshot() == files.sorted())
    }

    @Test func aWindowWithoutExtraTabsSavesAsBefore() async throws {
        let fixture = try Fixture(["a/", "b/", "c/", "home/"])
        defer { fixture.close() }
        let owner = try fixture.open("a", second: "b")
        await fixture.loaded()
        for includingNavigation in [false, true] {
            let saved = Workspaces.workspace(named: "Work", of: [owner], includingNavigation: includingNavigation)
            #expect(saved.paneTabs == nil)
            let json = try #require(String(data: try JSONEncoder().encode(saved), encoding: .utf8))
            #expect(!json.contains("paneTabs"))
        }
        // A tab opened and closed again leaves nothing behind.
        let extra = try #require(owner.openPaneTab(at: fixture.url("c"), inSide: 0))
        #expect(Workspaces.workspace(named: "Work", of: [owner]).paneTabs != nil)
        #expect(owner.closeTab(extra))
        #expect(Workspaces.workspace(named: "Work", of: [owner], includingNavigation: true).paneTabs == nil)
        #expect(fixture.tree.snapshot() == ["a/", "b/", "c/", "home/"])
    }

    @Test func aNamedWorkspaceKeepsTabsWithoutHistory() async throws {
        let files = ["a/", "b/", "b/inner/", "home/"]
        let fixture = try Fixture(files)
        defer { fixture.close() }
        let owner = try fixture.open("a")
        let b = try #require(owner.openPaneTab(at: fixture.url("b"), inSide: 0))
        await fixture.loaded()
        b.browser.restoreMode(.columns)
        b.history.back = [.folder(fixture.url("b/inner")), .recents]
        #expect(owner.showTab(owner.sides[0].tabs[0]))
        let named = Workspaces.workspace(named: "Work", of: [owner])
        let around = try #require(named.backgroundTabs(tab: 0, pane: 0))
        #expect(around.before.isEmpty && around.after.map(\.path) == [fixture.path("b")])
        #expect(around.after.first?.mode == BrowserViewMode.columns.rawValue)
        #expect((named.paneTabs ?? []).joined().allSatisfy { ($0.before + $0.after).allSatisfy { $0.navigation == nil } })
        fixture.services.workspaces.save(named, from: [owner])
        fixture.close()

        let saved = try #require(fixture.services.workspaces.named("Work"))
        await fixture.services.workspaces.open(saved)?.value
        let reopened = try #require(fixture.windows.opened.first)
        await fixture.loaded()
        #expect(paths(reopened.sides[0]) == ["a", "b"].map { PathSpelling.short(fixture.url($0)) })
        #expect(reopened.sides[0].shown == 0 && reopened.sides[0].tabs[1].browser.mode == .columns)
        #expect(reopened.sides[0].tabs[1].history.back.isEmpty)
        #expect(fixture.tree.snapshot() == files.sorted())
    }

    @Test func aShareUsedOnlyByABackgroundTabKeepsItsAddress() async throws {
        let files = ["local/", "share/", "share/Project/", "home/"]
        let fixture = try Fixture(files)
        defer { fixture.close() }
        let local = fixture.path("local"), mount = fixture.path("share"), project = fixture.path("share/Project")
        let address = "smb://nas.invalid/share"
        fixture.services.workspaces.all = [Workspace(name: "Work", tabs: [[local]], shares: [mount: address],
            paneTabs: [[SavedPaneTabs(after: [SavedPaneTab(path: project)])]])]
        let owner = try fixture.open("local")
        try #require(owner.openPaneTab(at: fixture.url("share/Project"), inSide: 0) != nil)
        #expect(owner.showTab(owner.sides[0].tabs[0]))
        owner.workspaceName = "Work"
        // Updating keeps the address saved before: the disks were never read at that mount point.
        fixture.services.workspaces.update("Work", from: try #require(owner.window))
        let updated = try #require(fixture.services.workspaces.named("Work"))
        #expect(updated.tabs == [[local]] && updated.shares == [mount: address])

        // Reopened with the share away: the background tab waits for it, and the address goes with what it waits for.
        let workspaces = Workspaces(services: fixture.services, patience: .seconds(10), mounts: MountLookup { _ in false }) {
            $0 != project && $0 != mount
        }
        let plan = await workspaces.plan(updated)
        #expect(plan.missing.isEmpty && plan.shares == [mount: address])
        #expect(plan.tabs.first?.first?.after.first?.waiting?.mountPoint == mount)
        fixture.close()
        let reopened = try #require(workspaces.openWindows(plan, name: "").first)
        let waiting = reopened.sides[0].tabs[1]
        #expect(waiting.waiting?.address == address && !reopened.isOnShow(waiting))
        #expect(Workspaces.workspace(named: "", of: [reopened]).shares == [mount: address])

        // Removing the folder on show keeps the share; removing the background tab's folder lets it go.
        #expect(updated.removing([local]).shares == [mount: address])
        #expect(updated.removing([project]).shares == nil)
        #expect(fixture.tree.snapshot() == files.sorted())
    }

    @Test func aBackgroundTabThatCannotBeSavedComesBackAtHome() async throws {
        let fixture = try Fixture(["shown/", "home/"])
        defer { fixture.close() }
        let owner = try fixture.open("shown")
        let archive = ArchiveCache.root.appending(path: "test-\(UUID().uuidString)/contents", directoryHint: .isDirectory)
        let container = fixture.services.copies.containerCopies.root.appending(path: "c1/files", directoryHint: .isDirectory)
        try #require(owner.openPaneTab(at: archive, inSide: 0) != nil)
        try #require(owner.openPaneTab(at: container, inSide: 0) != nil)
        #expect(owner.showTab(owner.sides[0].tabs[0]))
        await fixture.loaded()
        let session = Workspaces.workspace(named: "", of: [owner], includingNavigation: true)
        #expect(session.backgroundTabs(tab: 0, pane: 0)?.after.map(\.path) == [Places.home.path, Places.home.path])
        // A named workspace keeps what a pane on show would keep: only a container's files are gone after quitting.
        let named = Workspaces.workspace(named: "Work", of: [owner])
        #expect(named.backgroundTabs(tab: 0, pane: 0)?.after.map(\.path) == [archive.lexicallyStandardized.path, Places.home.path])
        #expect(fixture.tree.snapshot() == ["home/", "shown/"])
    }

    // MARK: - Planning

    @Test func planningLooksAtBackgroundTabsToo() async throws {
        let fixture = try Fixture(["here/", "home/"])
        defer { fixture.close() }
        let server = RemoteServer(id: UUID().uuidString, kind: .sftp, name: "Background", host: "background.invalid")
        try fixture.services.remote.servers.save(server)
        let top = fixture.services.remote.copies.top(of: server.id)
        let here = fixture.path("here"), gone = fixture.path("gone")
        let share = "/Volumes/StrataShare-\(UUID().uuidString)", onShare = share + "/Project"
        let disk = "/Volumes/StrataDisk-\(UUID().uuidString)", onDisk = disk + "/Old"
        let onServer = top.appending(path: "www", directoryHint: .isDirectory).path
        let asked = Mutex<[String]>([])
        let workspaces = Workspaces(services: fixture.services, patience: .seconds(10), mounts: MountLookup { _ in false }) { path in
            asked.withLock { $0.append(path) }
            return path == here
        }
        let saved = Workspace(name: "Work", tabs: [[here]], shares: [share: "smb://nas.invalid/share"],
            paneTabs: [[SavedPaneTabs(before: [SavedPaneTab(path: gone)],
                                      after: [SavedPaneTab(path: onShare), SavedPaneTab(path: onDisk), SavedPaneTab(path: onServer)])]])
        let plan = await workspaces.plan(saved)
        let shown = try #require(plan.tabs.first?.first)
        #expect(shown.path == here && shown.waiting == nil && shown.before.isEmpty)
        #expect(plan.missing == [gone] && plan.offline == [onDisk] && plan.shares == [share: "smb://nas.invalid/share"])
        #expect(shown.after.map(\.path) == [onShare, onDisk, onServer])
        #expect(shown.after.map(\.waiting) == [WaitingFolder(path: onShare, mountPoint: share, address: "smb://nas.invalid/share"),
                                               WaitingFolder(path: onDisk), WaitingFolder(path: onServer, server: server.id)])
        let reads = asked.withLock { $0 }
        #expect(Set([here, gone, onShare, onDisk]).isSubset(of: Set(reads)))
        #expect(!reads.contains { $0.hasPrefix(top.path) })
        #expect(fixture.tree.snapshot() == ["here/", "home/"])
    }

    // MARK: - Waiting tabs

    @Test(.timeLimit(.minutes(3))) func aBackgroundTabWaitsForItsShare() async throws {
        let files = ["left/", "right/", "mnt/", "mnt/Project/", "mnt/Other/", "home/"]
        let fixture = try Fixture(files)
        defer { fixture.close() }
        let share = "/Volumes/StrataShare-\(UUID().uuidString)", address = "smb://nas.invalid/share"
        let saved = Workspace(name: "", tabs: [[fixture.path("left"), fixture.path("right")]], shares: [share: address],
            paneTabs: [[SavedPaneTabs(after: [SavedPaneTab(path: share + "/Project", mode: BrowserViewMode.list.rawValue),
                                              SavedPaneTab(path: share + "/Other")]), SavedPaneTabs()]])
        let root = fixture.tree.root.lexicallyStandardized.path
        let plan = WorkspacePlan(saved, answer: { $0.hasPrefix(root) })
        let (asked, ask) = AsyncStream<String>.makeStream()
        let release = DispatchSemaphore(value: 0)
        defer { for _ in 0..<2 { release.signal() } }
        let workspaces = Workspaces(services: fixture.services, patience: .seconds(120), mounts: MountLookup { _ in false }) { path in
            ask.yield(path)
            release.wait()
            return true
        }
        let owner = try #require(workspaces.openWindows(plan, name: "").first)
        try #require(owner.sides.map(\.tabs.count) == [3, 1])
        let project = owner.sides[0].tabs[1]
        var other: Pane? = owner.sides[0].tabs[2]
        let right = owner.panes[1], focused = owner.pane
        #expect(project.waiting?.mountPoint == share && project.waiting?.address == address)
        #expect(PathSpelling.short(project.location) == PathSpelling.short(Places.home) && !owner.isOnShow(project))

        let settling = Task { await workspaces.showShareFolders(of: [owner], mounted: [share: fixture.path("mnt")], mountedNow: []) }
        var requests = asked.makeAsyncIterator(), read: Set<String> = []
        while read.count < 2, let path = await requests.next() { read.insert(path) }
        #expect(read == [fixture.path("mnt/Project"), fixture.path("mnt/Other")])

        // While both are read: Project moves to the other side, ahead of the tab on show there (as dragging a tab
        // does), and Other is closed.
        owner.sides[0].tabs.removeAll { $0 === project }
        owner.sides[1].tabs.insert(project, at: 0)
        owner.sides[1].shown += 1
        #expect(owner.closeTab(try #require(other)))
        weak var closed = other
        other = nil
        try await until { closed == nil }

        release.signal()
        release.signal()
        let gone = await settling.value
        #expect(gone.isEmpty && closed == nil)
        #expect(project.waiting == nil && shows(project, fixture.url("mnt/Project")) && project.browser.mode == .list)
        #expect(owner.side(of: project) == 1 && owner.panes[1] === right && owner.pane === focused)
        #expect(owner.allPanes.count == 3)
        await fixture.loaded()
        #expect(fixture.tree.snapshot() == files.sorted())
    }

    @Test func aBackgroundTabSettlingTakesNoFocus() async throws {
        let files = ["shown/", "later/", "home/"]
        let fixture = try Fixture(files)
        defer { fixture.close() }
        let later = fixture.path("later")
        let saved = Workspace(name: "Work", tabs: [[fixture.path("shown")]],
            paneTabs: [[SavedPaneTabs(after: [SavedPaneTab(path: later, mode: BrowserViewMode.list.rawValue)])]])
        var plan = WorkspacePlan(saved, exists: { _ in true })
        plan.tabs[0][0].after[0].waiting = WaitingFolder(path: later, mode: BrowserViewMode.list.rawValue)
        let owner = try #require(fixture.services.workspaces.openWindows(plan, name: saved.name).first)
        owner.applyModes([BrowserViewMode.grid.rawValue])
        await fixture.loaded()
        let tab = owner.sides[0].tabs[1], shown = owner.pane
        try #require(tab.waiting != nil)
        let window = try #require(owner.window), field = NSTextField(string: "")
        window.contentView?.addSubview(field)
        try #require(window.makeFirstResponder(field))
        let editor = try #require(window.firstResponder as? NSTextView)

        await fixture.services.workspaces.open(saved)?.value
        #expect(tab.waiting == nil && shows(tab, fixture.url("later")) && tab.browser.mode == .list)
        #expect(window.firstResponder === editor && owner.pane === shown && !owner.isOnShow(tab))
        let item = try #require(owner.toolbarItems.viewMode)
        #expect(item.selectedIndex == BrowserViewMode.grid.position && shown.browser.mode == .grid)
        await fixture.loaded()
        #expect(fixture.tree.snapshot() == files.sorted())
    }

    @Test func restoringHiddenTabsDoesNotInventVisits() async throws {
        let fixture = try Fixture(["shown/", "before/", "after/", "home/"])
        defer { fixture.close() }
        let saved = Workspace(name: "", tabs: [[fixture.path("shown")]], paneTabs: [[
            SavedPaneTabs(before: [SavedPaneTab(path: fixture.path("before"))], after: [SavedPaneTab(path: fixture.path("after"))])
        ]])
        let plan = WorkspacePlan(saved, exists: { _ in true })
        let owner = try #require(fixture.services.workspaces.openWindows(plan, name: "").first)
        await fixture.loaded()
        try #require(owner.allPanes.count == 3)
        let visits = fixture.services.visits.ranked().map(PathSpelling.short)
        #expect(!visits.contains(PathSpelling.short(fixture.url("before"))))
        #expect(!visits.contains(PathSpelling.short(fixture.url("after"))))
    }

    enum SavedConnection: CaseIterable { case connected, disconnected, replaced }

    @Test(arguments: SavedConnection.allCases)
    func restoringASideResumesOnlyItsLiveServerConnection(state: SavedConnection) async throws {
        let logins = Mutex(0)
        let fixture = try Fixture(["local/", "home/"], connector: RemoteConnector { _, _ in
            logins.withLock { $0 += 1 }
            return RecordingBackend()
        })
        defer { fixture.close() }
        let remote = fixture.services.remote
        let server = RemoteServer(id: UUID().uuidString, kind: .sftp, name: "Site", host: "site.invalid")
        try remote.servers.save(server)
        _ = try await remote.sessions.backend(for: server)
        let top = try remote.copies.prepare(server)
        let project = top.appending(path: "project", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let owner = try fixture.windows.open(fixture.url("local"), services: fixture.services, second: top)
        let left = owner.pane
        try #require(owner.openPaneTab(at: project, inSide: 1) != nil)
        await fixture.loaded()
        try #require(owner.focusTab(left))
        owner.toggleDualPane(nil)
        switch state {
        case .connected: break
        case .disconnected: await remote.sessions.disconnect(server.id)
        case .replaced:
            var replacement = server
            replacement.host = "replacement.invalid"
            try remote.servers.save(replacement)
        }
        owner.toggleDualPane(nil)
        await owner.hiddenSideRestore?.value
        await fixture.loaded()
        try #require(owner.isDualPane && owner.sides[1].tabs.count == 2)
        for (tab, folder) in zip(owner.sides[1].tabs, [top, project]) {
            switch state {
            case .connected: #expect(tab.waiting == nil && shows(tab, folder))
            case .replaced: #expect(tab.waiting == nil && shows(tab, Places.home))
            case .disconnected:
                #expect(tab.waiting?.server == server.id && tab.waiting?.path == folder.path)
                #expect(shows(tab, Places.home))
            }
        }
        #expect(logins.withLock { $0 } == 1)
    }

    @Test(arguments: [true, false])
    func aFailedServerConnectionOnlyPresentsInItsOriginalTab(changeTab: Bool) async throws {
        let gate = PreviewReadGate<Void>()
        let fixture = try Fixture(["a/", "b/", "home/"], connector: RemoteConnector { _, _ in
            try await gate.read()
            throw RemoteError.unknownServer
        })
        defer { fixture.close() }
        let owner = try fixture.open("a"), tab = owner.pane
        let other = try #require(owner.openPaneTab(at: fixture.url("b")))
        await fixture.loaded()
        try #require(owner.showTab(tab))
        let server = RemoteServer(id: UUID().uuidString, kind: .sftp, name: "Site", host: "site.invalid")
        try fixture.services.remote.servers.save(server)
        let work = owner.openServer(server)
        await gate.waitUntilStarted()
        if changeTab {
            try #require(owner.showTab(other))
            try #require(owner.showTab(tab))
        }
        gate.finish(.success(()))
        await work.value
        #expect(fixture.windows.alerts.count == (changeTab ? 0 : 1))
        if !changeTab { #expect(fixture.windows.alerts.first?.window === owner.window) }
    }

    @Test func serverDeletionApprovalExpiresWhenItsTabIsHidden() async throws {
        let backend = RecordingBackend()
        let fixture = try Fixture(["a/", "home/"], connector: RemoteConnector { _, _ in backend })
        defer { fixture.close() }
        let remote = fixture.services.remote
        let server = RemoteServer(id: UUID().uuidString, kind: .sftp, name: "Site", host: "site.invalid")
        try remote.servers.save(server)
        let top = try remote.copies.prepare(server)
        let owner = try fixture.windows.open(top, services: fixture.services), tab = owner.pane
        let other = try #require(owner.openPaneTab(at: fixture.url("a")))
        await fixture.loaded()
        try #require(owner.showTab(tab))
        let file = top.appending(path: "one.txt"), neighbour = top.appending(path: "one.txt.bak")
        tab.browser.showResults([file, neighbour].map { FileEntry(url: $0, values: URLResourceValues()) }, total: 2)
        tab.browser.select([file])
        try #require(tab.browser.selectedURLs == [file])
        tab.browser.serverCommands.delete(tab.browser.selectedURLs)
        let stale = try #require(fixture.windows.alerts.first)
        fixture.windows.alerts.removeAll()
        try #require(owner.showTab(other))
        try #require(owner.showTab(tab))
        stale.answer(.alertFirstButtonReturn)
        #expect(tab.browser.commandWork == nil && backend.changes.isEmpty)
        tab.browser.serverCommands.delete(tab.browser.selectedURLs)
        let fresh = try #require(fixture.windows.alerts.first)
        fixture.windows.alerts.removeAll()
        fresh.answer(.alertFirstButtonReturn)
        await tab.browser.commandWork?.value
        #expect(backend.changes == ["remove /one.txt"])
    }

    @Test func reopeningStartsNoServerLogin() async throws {
        let logins = Mutex(0)
        let fixture = try Fixture(["local/", "other/", "home/"], reads: nil, connector: RemoteConnector { _, _ in
            logins.withLock { $0 += 1 }
            throw RemoteError.unknownServer
        })
        defer { fixture.close() }
        let server = RemoteServer(id: UUID().uuidString, kind: .sftp, name: "Background", host: "background.invalid")
        try fixture.services.remote.servers.save(server)
        let www = fixture.services.remote.copies.top(of: server.id).appending(path: "www", directoryHint: .isDirectory).path
        let history = SavedNavigation(current: SavedDestination(kind: "folder", path: "/www", server: server.id),
            back: [SavedDestination(kind: "folder", path: "/", server: server.id), SavedDestination(kind: "folder", path: fixture.path("local"))])
        let serverSearch = SavedNavigation(current: SavedDestination(kind: "search", path: "/www", server: server.id, query: "x"))
        let saved = Workspace(name: "", tabs: [[fixture.path("local")]], activePanes: [0],
            paneTabs: [[SavedPaneTabs(after: [SavedPaneTab(path: www, navigation: history),
                                              SavedPaneTab(path: fixture.path("other"), navigation: serverSearch)])]])
        fixture.environment.defaults.set(try #require(SessionStorage.encode([saved])), forKey: "lastSession")
        fixture.services.windowSession = WindowSession(services: fixture.services)
        await fixture.services.windowSession.reopen(at: fixture.url("home"))?.value
        let owner = try #require(fixture.windows.opened.first)
        await fixture.loaded()
        let tabs = owner.sides[0].tabs
        try #require(tabs.count == 3)
        #expect(tabs[1].waiting?.server == server.id && tabs[1].waiting?.path == www)
        #expect(tabs[1].history.back.count == 2)
        #expect(tabs[2].deferred == nil && shows(tabs[2], fixture.url("other")))
        #expect(owner.snapshotPaneTabs(includingNavigation: true).first?.after.map(\.path) == [www, fixture.path("other")])
        #expect(logins.withLock { $0 } == 0)
        #expect(fixture.tree.snapshot() == ["home/", "local/", "other/"])
    }

    @Test func aMissingShownTabGivesItsPlaceToTheNeighbour() async throws {
        let files = ["a/", "b/", "c/", "home/"]
        let fixture = try Fixture(files)
        defer { fixture.close() }
        let owner = try fixture.open("a")
        let b = try #require(owner.openPaneTab(at: fixture.url("b"), inSide: 0))
        try #require(owner.openPaneTab(at: fixture.url("c"), inSide: 0) != nil)
        #expect(owner.showTab(b))
        await fixture.loaded()
        let saved = Workspaces.workspace(named: "", of: [owner], includingNavigation: true)
        fixture.close()
        let missing = fixture.path("b")
        let workspaces = Workspaces(services: fixture.services, patience: .seconds(10), mounts: MountLookup { _ in false }) { $0 != missing }
        let plan = await workspaces.plan(saved)
        #expect(plan.missing == [missing])
        let reopened = try #require(workspaces.openWindows(plan, name: "").first)
        #expect(paths(reopened.sides[0]) == ["a", "c"].map { PathSpelling.short(fixture.url($0)) })
        #expect(reopened.sides[0].shown == 1 && reopened.pane === reopened.sides[0].tabs[1])
        await fixture.loaded()
        #expect(fixture.tree.snapshot() == files.sorted())
    }

    @Test func tabsRestoreWhateverTheSettingIs() async throws {
        let files = ["a/", "b/", "home/"]
        let fixture = try Fixture(files)
        defer { fixture.close() }
        fixture.environment.preferences.tabsInPanes = true
        let owner = try fixture.open("a")
        try #require(owner.openPaneTab(at: fixture.url("b"), inSide: 0) != nil)
        #expect(owner.showTab(owner.sides[0].tabs[0]))
        await fixture.loaded()
        fixture.services.windowSession.save()
        fixture.close()
        fixture.environment.preferences.tabsInPanes = false
        fixture.services.windowSession = WindowSession(services: fixture.services)
        await fixture.services.windowSession.reopen(at: fixture.url("home"))?.value
        let reopened = try #require(fixture.windows.opened.first)
        #expect(paths(reopened.sides[0]) == ["a", "b"].map { PathSpelling.short(fixture.url($0)) })
        #expect(reopened.sides[0].shown == 0)
        await fixture.loaded()
        #expect(fixture.tree.snapshot() == files.sorted())
    }
}
