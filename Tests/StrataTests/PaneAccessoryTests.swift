import AppKit
import Testing
@testable import Strata
@testable import StrataConnections
@testable import StrataFiles
@testable import StrataModel

private extension PaneAccessory {
    func controls<Control: NSControl>(_ type: Control.Type) throws -> [Control] {
        let stack = try #require(view.subviews.compactMap { $0 as? NSStackView }.first)
        return stack.views.compactMap { $0 as? Control }
    }

    func firstControl<Control: NSControl>(_ type: Control.Type) throws -> Control {
        let matches = try controls(type)
        return try #require(matches.first)
    }
}

@MainActor struct PaneAccessoryTests {
    @MainActor private final class Fixture {
        let files: TestTree
        let environment: IndependentEnvironment
        let controller: BrowserWindowController
        let window: NSWindow
        let local: Pane
        let other: Pane
        let server: RemoteServer
        let root: URL

        init(directories: DirectoryReader? = nil) async throws {
            _ = NSApplication.shared
            let paths = (1...16).map { "local/file-\($0).txt" }
            let files = try TestTree(paths + ["other/"])
            self.files = files
            let entries = paths.compactMap { FileEntry(url: files.url($0)) }
            let folder = files.url("local")
            let reader = directories ?? DirectoryReader { url, _, _ in url.fileViewKey == folder.fileViewKey ? entries : [] }
            environment = try IndependentEnvironment(directories: reader, readPlaces: { _ in .init() }, homeFolder: folder)
            environment.preferences.viewMode = BrowserViewMode.list.rawValue
            environment.preferences.indexesFiles = false
            environment.preferences.tabsInPanes = true
            server = RemoteServer(id: UUID().uuidString, kind: .sftp, name: "Studio", host: "studio.invalid")
            try environment.services.remote.servers.save(server)
            root = try environment.services.remote.copies.prepare(server)
            controller = BrowserWindowController(location: folder, secondPane: root, services: environment.services)
            controller.split.splitView.autosaveName = nil
            let owner = controller
            window = try #require(owner.window)
            window.setFrameAutosaveName("")
            window.setContentSize(NSSize(width: 1180, height: 670))
            try #require(owner.panes.count == 2)
            local = owner.panes[0]
            other = owner.panes[1]
            for pane in owner.panes { await pane.browser.directoryReads.task?.value }
            await layout()
        }

        func close() {
            controller.allPanes.forEach { $0.stopBackgroundWork() }
            window.contentViewController = nil
            controller.close()
        }

        func layout() async {
            await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
            window.contentView?.superview?.layoutSubtreeIfNeeded()
        }

        func focus(_ target: Pane) async throws {
            try #require(window.makeFirstResponder(target.browser.focusView))
            await layout()
            try #require(controller.pane === target)
        }

        func top(_ pane: Pane) -> CGFloat {
            let view = pane.browser.view
            return view.convert(view.bounds, to: nil).maxY
        }

        func action(in owner: Pane) throws -> NSButton {
            let bar = try #require(owner.notices.bar)
            return try bar.firstControl(NSButton.self)
        }

        func checkHit(_ control: NSControl) throws {
            let root = try #require(window.contentView?.superview)
            let rect = control.convert(control.bounds, to: root.superview)
            let hit = try #require(root.hitTest(NSPoint(x: rect.midX, y: rect.midY)))
            #expect(hit === control || hit.isDescendant(of: control))
        }

        func checkSearchControls(in bar: SearchScopeBar) throws {
            let controls = try bar.controls(NSControl.self)
            try #require(controls.count == 4)
            for control in controls {
                try checkHit(control)
                let frame = control.convert(control.bounds, to: bar.view)
                #expect(!control.isHiddenOrHasHiddenAncestor && control.window === window)
                #expect(!frame.isEmpty)
                #expect(bar.view.bounds.contains(frame), "\(type(of: control)) at \(frame) in \(bar.view.bounds)")
            }
        }

        func status(in pane: Pane) throws -> NSTextField {
            let views = pane.host.view.subviews.flatMap(\.subviews)
            let status = try #require(views.compactMap { $0 as? BrowserStatusView }.first)
            return status.label
        }

        func checkHitTarget() async throws {
            try await focus(other)
            let controls = try #require(other.notices.bar as PaneAccessory? ?? other.scopeBar)
            #expect(controls.view.window === window)
            let table = local.browser.outlineView
            try #require(table.numberOfRows > 4)
            let row = table.rect(ofRow: 4)
            let point = NSPoint(x: row.minX + 64, y: row.midY)
            try #require(table.visibleRect.contains(point))
            let pointer = table.convert(point, to: nil)
            let before = try #require(table.item(atRow: 4) as? FileNode)
            let top = top(local)
            #expect(self.top(other) == top)

            try await focus(local)
            #expect(controls.view.window === window)
            let index = table.row(at: table.convert(pointer, from: nil))
            try #require(index >= 0)
            #expect(table.item(atRow: index) as? FileNode === before)
            #expect(self.top(local) == top && self.top(other) == top)
        }
    }

    @Test func theLocalFileUnderThePointerStaysPutWhenFocusLeavesAServerOrSearch() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        try await fixture.checkHitTarget()
        fixture.controller.go(.search("file", scope: fixture.files.url("other")), in: fixture.other)
        try await fixture.checkHitTarget()
    }

    @Test func theViewportStaysLevelInEveryViewWithTabsAndBothAddressBars() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let controller = fixture.controller
        _ = try #require(controller.openPaneTab(at: fixture.files.url("other"), inSide: 0))
        try #require(controller.showTab(fixture.local))
        fixture.environment.preferences.dualPaneAddressBars = true
        for mode in BrowserViewMode.ordered {
            fixture.local.browser.setMode(mode, remember: false)
            try await fixture.focus(fixture.other)
            let top = fixture.top(fixture.local)
            try #require(fixture.local.browser.mode == mode)
            #expect(fixture.top(fixture.other) == top)
            try await fixture.focus(fixture.local)
            #expect(fixture.top(fixture.local) == top && fixture.top(fixture.other) == top)
        }
    }

    @Test(arguments: [false, true])
    func aLocalPairNeedsNoExtraRowAndTheNoticeFollowsItsTabAcrossTheDivider(addressBars: Bool) async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let controller = fixture.controller
        fixture.environment.preferences.dualPaneAddressBars = addressBars
        let main = controller.split.splitViewItems[1]
        let remote = fixture.other
        let local = try #require(controller.openPaneTab(at: fixture.files.url("other"), inSide: 1))
        await fixture.layout()
        let fullHeight = fixture.top(fixture.local)
        #expect(main.topAlignedAccessoryViewControllers.isEmpty)
        #expect(fixture.top(local) == fullHeight)

        try #require(controller.showTab(remote))
        await fixture.layout()
        let aligned = fixture.top(fixture.local)
        #expect(aligned == fullHeight && fixture.top(remote) == aligned)
        let oldButton = try fixture.action(in: remote)
        #expect(oldButton.isDescendant(of: controller.sides[1].container.view))
        try fixture.checkHit(oldButton)
        try #require(controller.moveTab(remote, toSide: 0))
        await fixture.layout()
        #expect(controller.panes[0] === remote && controller.panes[1] === local)
        let moved = try fixture.action(in: remote)
        #expect(moved.isDescendant(of: controller.sides[0].container.view))
        try fixture.checkHit(moved)
        if !addressBars {
            let strip = controller.sides[0].container.strip
            #expect(strip.convert(strip.bounds, to: nil).maxX <= moved.convert(moved.bounds, to: nil).minX)
        }
        #expect(oldButton.window == nil)
        #expect(fixture.top(local) == aligned && fixture.top(remote) == aligned)
        try #require(controller.closeTab(remote))
        await fixture.layout()
        #expect(remote.notices.bar == nil && main.topAlignedAccessoryViewControllers.isEmpty && moved.window == nil)
        // With address bars, closing the last extra tab also returns the height of the tab strip.
        #expect(fixture.top(local) == fullHeight + (addressBars ? PaneTabStrip.height : 0))
    }

    @Test(arguments: [false, true])
    func aSinglePaneShowsTheFullNoticeOrSearchAndRetiresTheOldControls(searching: Bool) async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let controller = fixture.controller, owner = fixture.other
        let main = controller.split.splitViewItems[1]
        if searching {
            controller.go(.folder(fixture.files.url("other")), in: owner)
            controller.go(.search("file", scope: owner.location), in: owner)
            await owner.search.task?.value
        }
        try await fixture.focus(owner)
        let header = try #require(owner.host.headerControls.accessory)
        let oldButton = try searching ? nil : fixture.action(in: owner)
        controller.toggleDualPane(at: nil)
        await fixture.layout()
        let toolbar = try #require(main.topAlignedAccessoryViewControllers.first as? PaneAccessory)
        #expect(toolbar.placement == .toolbar && owner.host.headerControls.accessory == nil)
        #expect(header.view.window == nil && controller.pane === owner)
        let label = try toolbar.firstControl(NSTextField.self)
        if searching {
            #expect(owner.scopeBar === toolbar && (header as? SearchScopeBar)?.onSave == nil)
            #expect(!label.stringValue.isEmpty && label.stringValue == owner.search.summary)
        } else {
            #expect(owner.notices.bar === toolbar && label.stringValue.contains(fixture.server.name))
            if let oldButton { _ = oldButton.sendAction(oldButton.action, to: oldButton.target) }
            #expect(owner.location == fixture.root)
        }
        controller.toggleDualPane(at: fixture.files.url("local"))
        await fixture.layout()
        #expect(main.topAlignedAccessoryViewControllers.isEmpty)
        #expect(owner.host.headerControls.accessory?.placement == .header)
        #expect(fixture.top(owner) == fixture.top(controller.panes[1]))
    }

    @Test(.timeLimit(.minutes(1)))
    func disconnectOnTheUnfocusedSideLeavesTheOtherServerAlone() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let controller = fixture.controller, remote = fixture.environment.services.remote
        let second = RemoteServer(id: UUID().uuidString, kind: .sftp, name: "Build", host: "build.invalid")
        try remote.servers.save(second)
        let build = try remote.copies.prepare(second)
        controller.go(.folder(build), in: fixture.local)
        await fixture.local.browser.directoryReads.task?.value
        try await fixture.focus(fixture.local)
        let original = try #require(fixture.local.notices.bar)
        let button = try fixture.action(in: fixture.other)
        #expect(button.title == String(localized: "Disconnect"))
        try #require(button.sendAction(button.action, to: button.target))
        while remote.connections.activeHandoffCount > 0 {
            try Task.checkCancellation()
            await Task.yield()
        }
        #expect(controller.pane === fixture.local && fixture.local.location == build)
        #expect(fixture.local.notices.bar === original)
        #expect(fixture.other.location == fixture.environment.services.homeFolder)
        #expect(fixture.other.notices.bar == nil)
        #expect(remote.servers.server(id: fixture.server.id) == fixture.server)
        #expect(remote.servers.server(id: second.id) == second)
    }

    @Test func onlyTheOpenFolderShowsItsErrorAndReloadReadsThatPane() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let controller = fixture.controller, root = fixture.root
        let child = root.appending(path: "child", directoryHint: .isDirectory)
        controller.go(.folder(child), in: fixture.local)
        await fixture.local.browser.directoryReads.task?.value
        try await fixture.focus(fixture.other)
        let parent = try #require(fixture.other.notices.bar)
        let generation = fixture.other.browser.directoryReads.generation
        let failure = Notification(name: .containerCopyProblem,
            userInfo: ["folder": child, "copyRoot": fixture.environment.services.remote.copies.root.path, "message": "Offline"])
        controller.containerCopyProblem(failure)
        let reload = try fixture.action(in: fixture.local)
        #expect(reload.title == String(localized: "Reload"))
        try await fixture.focus(fixture.local)
        try await fixture.focus(fixture.other)
        #expect(fixture.local.notices.problem?.text == "Offline")
        #expect(fixture.other.notices.bar === parent && fixture.other.notices.problem == nil)
        let childGeneration = fixture.local.browser.directoryReads.generation
        try #require(reload.sendAction(reload.action, to: reload.target))
        await fixture.local.browser.directoryReads.task?.value
        #expect(fixture.local.browser.directoryReads.generation > childGeneration)
        #expect(fixture.other.browser.directoryReads.generation == generation)
        #expect(fixture.local.notices.problem == nil && controller.pane === fixture.other)
        #expect(try fixture.action(in: fixture.local).title == String(localized: "Disconnect"))
        controller.containerCopyProblem(failure)
        fixture.local.browser.reloadFolder(nil)
        #expect(fixture.local.notices.problem == nil && fixture.other.notices.bar === parent)
    }

    @Test(.timeLimit(.minutes(1)), arguments: [BrowserViewMode.list, .columns])
    func aFailedSubfolderIsReportedOnlyWhereItIsOpen(_ mode: BrowserViewMode) async throws {
        let (invalidations, observed) = AsyncStream<URL>.makeStream()
        defer { observed.finish() }
        let reader = DirectoryReader(invalidate: { observed.yield($0) }) { folder, _, _ in
            guard folder.lastPathComponent != "Reports" else { return [] }
            let child = folder.appending(path: "Reports", directoryHint: .isDirectory)
            return [ActionFixtures.entry(child, folder: true)]
        }
        let fixture = try await Fixture(directories: reader)
        defer { fixture.close() }
        let controller = fixture.controller, browser = fixture.other.browser
        let child = fixture.root.appending(path: "Reports", directoryHint: .isDirectory)
        controller.go(.folder(fixture.root), in: fixture.local)
        await fixture.local.browser.directoryReads.task?.value
        browser.setMode(mode, remember: false)
        if mode == .columns {
            let columns = try #require(browser.columnController)
            columns.select([child])
            try #require(columns.showsChild(child))
        } else {
            let node = try #require(browser.node(for: child))
            browser.outlineView.expandItem(node)
            try #require(browser.outlineView.isItemExpanded(node))
        }
        try await fixture.focus(fixture.local)
        let failure = Notification(name: .containerCopyProblem,
            userInfo: ["folder": child, "copyRoot": fixture.environment.services.remote.copies.root.path, "message": "Offline"])
        controller.containerCopyProblem(failure)
        #expect(fixture.other.notices.problem?.text == "Offline")
        #expect(fixture.local.notices.problem == nil)
        let retry = try fixture.action(in: fixture.other)
        try #require(retry.title == String(localized: "Reload"))
        #expect(try fixture.action(in: fixture.local).title == String(localized: "Disconnect"))
        var updates = invalidations.makeAsyncIterator()
        try #require(retry.sendAction(retry.action, to: retry.target))
        let refreshed = await updates.next()
        #expect(refreshed?.fileViewKey == child.fileViewKey)
        #expect(fixture.other.notices.problem == nil && controller.pane === fixture.local)
        if mode == .list {
            let node = try #require(browser.node(for: child))
            controller.containerCopyProblem(failure)
            let stale = try fixture.action(in: fixture.other)
            browser.outlineView.collapseItem(node)
            #expect(fixture.other.notices.problem == nil && stale.window == nil)
            let original = browser.directoryReads.generation
            _ = stale.sendAction(stale.action, to: stale.target)
            #expect(browser.directoryReads.generation == original)
        }
    }

    @Test func aNewConnectionSupersedesOnlyItsOwnControlsAndRestoresSearchOnCancel() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let controller = fixture.controller, search = fixture.local
        controller.go(.search("file", scope: search.location), in: search)
        await search.search.task?.value
        try await fixture.focus(fixture.other)
        let first = PreviewReadGate<URL>(), next = PreviewReadGate<URL>(), peer = PreviewReadGate<URL>()
        defer { [first, next, peer].forEach { $0.finish(.failure(CancellationError())) } }
        func connect(_ gate: PreviewReadGate<URL>, in owner: Pane) -> Task<Void, Never> {
            controller.openFolder(in: owner, notice: .init(symbol: "network", text: "Connecting"),
                                  operation: { try await gate.read() }, failed: { _ in Issue.record("Cancelled connection presented an error") })
        }
        let old = connect(first, in: search)
        await first.waitUntilStarted()
        let oldBar = try #require(search.notices.bar)
        let oldCancel = try fixture.action(in: search)
        let opening = connect(next, in: search)
        let other = connect(peer, in: fixture.other)
        await next.waitUntilStarted()
        await peer.waitUntilStarted()
        let otherCancel = try fixture.action(in: fixture.other)
        let cancel = try fixture.action(in: search)
        #expect(oldBar !== search.notices.bar && old.isCancelled)
        _ = oldCancel.sendAction(oldCancel.action, to: oldCancel.target)
        first.finish(.success(fixture.files.url("other")))
        await old.value
        #expect(!opening.isCancelled && !other.isCancelled)
        try #require(cancel.sendAction(cancel.action, to: cancel.target))
        #expect(opening.isCancelled && !other.isCancelled && search.notices.bar == nil)
        #expect(search.scopeBar?.view.window === fixture.window)
        try #require(otherCancel.sendAction(otherCancel.action, to: otherCancel.target))
        #expect(other.isCancelled && controller.pane === fixture.other)
        next.finish(.failure(CancellationError()))
        peer.finish(.success(fixture.files.url("other")))
        await opening.value
        await other.value
        #expect(search.destination == .search("file", scope: search.location) && fixture.other.location == fixture.root)
    }

    @Test func bothSearchBarsKeepTheirOwnScopeCaseSummaryAndSaveAction() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let controller = fixture.controller, left = fixture.local, right = fixture.other
        let otherFolder = fixture.files.url("other")
        controller.go(.folder(otherFolder), in: right)
        controller.go(.search("file", scope: left.location), in: left)
        controller.go(.search("keep", scope: otherFolder), in: right)
        await left.search.task?.value
        await right.search.task?.value
        try await fixture.focus(right)
        let leftBar = try #require(left.scopeBar), rightBar = try #require(right.scopeBar)
        #expect(leftBar !== rightBar && leftBar.view.window === fixture.window && rightBar.view.window === fixture.window)
        #expect(leftBar.view.toolTip == left.search.summary)
        #expect(rightBar.view.toolTip == right.search.summary)
        let leftStatus = try fixture.status(in: left), rightStatus = try fixture.status(in: right)
        #expect(!leftStatus.stringValue.isEmpty && leftStatus.stringValue == left.search.summary)
        #expect(!rightStatus.stringValue.isEmpty && rightStatus.stringValue == right.search.summary)
        #expect(leftStatus.toolTip == left.search.summary && rightStatus.toolTip == right.search.summary)
        let oldSave = try #require(leftBar.onSave)
        let match = try leftBar.firstControl(NSButton.self)
        match.state = .on
        try #require(match.sendAction(match.action, to: match.target))
        #expect(controller.pane === left && left.destination == .search("file case:", scope: left.location))
        #expect(left.search.summary.isEmpty && rightStatus.stringValue == right.search.summary)
        #expect(right.destination == .search("keep", scope: otherFolder))
        oldSave()
        #expect(fixture.environment.services.savedSearches.all.isEmpty)
        let segment = try rightBar.firstControl(NSSegmentedControl.self)
        segment.selectedSegment = 0
        try #require(segment.sendAction(segment.action, to: segment.target))
        #expect(controller.pane === right && right.destination == .search("keep", scope: nil))
        #expect(left.destination == .search("file case:", scope: left.location))
        let save = try #require(leftBar.onSave)
        save()
        #expect(controller.pane === left)
        #expect(fixture.environment.services.savedSearches.all == [
            SavedSearch(name: "file case:", query: "file case:", scopePath: left.location.path),
        ])
        let hidden = try #require(rightBar.onSave)
        _ = try #require(controller.openPaneTab(at: otherFolder, inSide: 1))
        hidden()
        #expect(fixture.environment.services.savedSearches.all.count == 1)
        #expect(rightBar.view.window == nil && controller.pane !== right)
        try #require(controller.showTab(right))
        hidden()
        #expect(fixture.environment.services.savedSearches.all.count == 1)
        let current = try #require(right.scopeBar?.onSave)
        current()
        #expect(fixture.environment.services.savedSearches.all.last?.query == "keep")
    }

    @Test func selectionAndFilteredResultsKeepTheirCountsInTheCompactFooter() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let owner = fixture.local, browser = owner.browser
        fixture.controller.go(.search("file", scope: owner.location), in: owner)
        await owner.search.task?.value
        try await fixture.focus(owner)
        let label = try fixture.status(in: owner)
        let summary = owner.search.summary
        try #require(browser.outlineView.numberOfRows > 1 && !summary.isEmpty)
        #expect(label.stringValue == summary)
        browser.outlineView.selectRowIndexes([0], byExtendingSelection: false)
        #expect(label.stringValue.hasPrefix(summary) && label.stringValue != summary)
        browser.setFilter("file-13")
        await fixture.layout()
        try #require(browser.visibleRows.count < browser.nodes.count)
        #expect(label.stringValue == browser.footer.details && label.stringValue != summary)
        browser.setFilter("")
        browser.outlineView.deselectAll(nil)
        await fixture.layout()
        #expect(label.stringValue == summary)
    }

    @Test func theSmallestPaneKeepsANoticeAndItsLongButtonReachable() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let controller = fixture.controller, pane = fixture.other
        let split = controller.split.panes.splitView
        split.setPosition(split.bounds.width - 300, ofDividerAt: 0)
        await fixture.layout()
        #expect(abs(controller.sides[1].container.view.bounds.width - 300) <= 1)
        let bar = try #require(pane.notices.bar)
        let label = try bar.firstControl(NSTextField.self)
        let button = try fixture.action(in: pane)
        let detail = try #require(label.toolTip)
        #expect(detail.contains(fixture.server.name) && detail != label.stringValue)
        #expect(label.stringValue == "SFTP")
        let disk = String(repeating: "Photos and designs ", count: 8)
        let notice = try #require(FolderNotice.otherTrashes(
            [.init(folder: fixture.files.url("other"), disk: disk, count: 3)], besides: Trash.home))
        bar.show(symbol: notice.symbol, text: notice.text, button: notice.button)
        await fixture.layout()
        #expect(abs(controller.sides[1].container.view.bounds.width - 300) <= 1)
        for control in [label as NSControl, button] {
            let frame = control.convert(control.bounds, to: bar.view)
            #expect(!control.isHiddenOrHasHiddenAncestor && control.window === fixture.window)
            #expect(frame.width >= 44 && bar.view.bounds.contains(frame))
        }
        #expect(label.toolTip == notice.text && button.toolTip == notice.button)
    }

    @Test func searchLeavesRoomForTabsAndKeepsTheCurrentTabBesideItsControls() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let controller = fixture.controller
        fixture.environment.preferences.dualPaneAddressBars = false
        controller.split.inspectorItem.isCollapsed = true
        controller.split.splitViewItems.first?.isCollapsed = true
        let second = try #require(controller.openPaneTab(at: fixture.local.location, inSide: 0))
        let side = controller.sides[0].container
        let strip = side.strip
        await fixture.layout()
        let split = controller.split.panes.splitView
        split.setPosition(515, ofDividerAt: 0)
        controller.go(.search("file", scope: second.location), in: second)
        await second.search.task?.value
        await fixture.layout()
        let first = try #require(strip.tabFrame(ObjectIdentifier(fixture.local)))
        #expect(first.minX >= -0.5)
        for width in [CGFloat(515), 300, 385, 515] {
            split.setPosition(width, ofDividerAt: 0)
            await fixture.layout()
            let selected = try #require(strip.tabFrame(ObjectIdentifier(second)))
            #expect(selected.minX >= -0.5 && selected.maxX <= strip.newButtonFrame.minX + 0.5)
            #expect(abs(side.view.bounds.width - width) <= 1)
            #expect(strip.hitTest(strip.convert(NSPoint(x: strip.newButtonFrame.midX, y: strip.bounds.midY),
                                               to: strip.superview)) === strip)
            let bar = try #require(second.scopeBar)
            try fixture.checkSearchControls(in: bar)
        }
    }

    @Test func searchAdaptsToTheDividerWithoutMovingIt() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let controller = fixture.controller, pane = fixture.local
        let split = controller.split.panes.splitView
        controller.split.inspectorItem.isCollapsed = true
        controller.split.splitViewItems.first?.isCollapsed = true
        await fixture.layout()
        split.setPosition(300, ofDividerAt: 0)
        await fixture.layout()
        let side = controller.sides[0].container.view
        try #require(abs(side.bounds.width - 300) <= 1)
        controller.go(.search("file", scope: pane.location), in: pane)
        await pane.search.task?.value
        let bar = try #require(pane.scopeBar)
        let scope = try bar.firstControl(NSSegmentedControl.self)
        await fixture.layout()
        #expect(abs(side.bounds.width - 300) <= 1)
        // A single large resize can skip the intermediate layout entirely.
        for width in [CGFloat(700), 300, 700, 385, 300, 700] {
            split.setPosition(width, ofDividerAt: 0)
            await fixture.layout()
            #expect(abs(side.bounds.width - width) <= 1, "Asked for \(width), got \(side.bounds.width)")
            if width == 300 { #expect(scope.image(forSegment: 0) != nil) }
            if width == 700 { #expect(scope.label(forSegment: 0)?.isEmpty == false) }
            try fixture.checkSearchControls(in: bar)
        }
    }

    @Test(arguments: [false, true])
    func longSearchTitlesAndSummariesNeverTakeSpaceFromTheOtherPane(addressBars: Bool) async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let controller = fixture.controller, owner = fixture.local
        fixture.environment.preferences.dualPaneAddressBars = addressBars
        let folderName = String(repeating: "レポート", count: 15)
        try fixture.files.add([folderName + "/"])
        let folder = fixture.files.url(folderName)
        let split = controller.split.panes.splitView
        split.setPosition(300, ofDividerAt: 0)
        await fixture.layout()
        let width = controller.sides[0].container.view.bounds.width
        controller.go(.folder(folder), in: owner)
        await owner.browser.directoryReads.task?.value
        controller.go(.search(String(repeating: "sample", count: 14), scope: folder), in: owner)
        await owner.search.task?.value
        try await fixture.focus(fixture.other)
        let bar = try #require(owner.scopeBar)
        let scope = try bar.firstControl(NSSegmentedControl.self)
        let label = try fixture.status(in: owner)
        #expect(abs(width - 300) <= 1 && controller.sides[0].container.view.bounds.width == width)
        #expect(scope.toolTip(forSegment: 1)?.contains(folderName) == true)
        #expect(label.toolTip?.contains(folderName) == true)
        try fixture.checkSearchControls(in: bar)
    }

    @Test func theSmallestPaneKeepsAllSearchActionsAndLongNamesStayAccessible() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let controller = fixture.controller, pane = fixture.local
        controller.go(.search("file", scope: pane.location), in: pane)
        await pane.search.task?.value
        let bar = try #require(pane.scopeBar)
        let scope = try bar.firstControl(NSSegmentedControl.self)
        let actions = try bar.controls(NSButton.self)
        try #require(actions.count == 3)
        let longName = String(repeating: "レポート", count: 40)
        let summary = String(repeating: "Search results ", count: 30)
        let split = controller.split.panes.splitView
        for position in [CGFloat(300), 620, 300] {
            split.setPosition(position, ofDividerAt: 0)
            await fixture.layout()
            bar.configure(folderName: longName, everywhere: false, matchCase: true, caseApplies: true)
            bar.setSummary(summary)
            await fixture.layout()
            #expect(scope.selectedSegment == 1 && scope.toolTip(forSegment: 1)?.contains(longName) == true)
            #expect(actions[0].state == .on)
            #expect(actions.allSatisfy { $0.toolTip?.isEmpty == false })
            try fixture.checkSearchControls(in: bar)
        }
        #expect(bar.view.toolTip == summary)
    }

    @Test func widerScopeButtonsKeepTheWholeSearchBarInsideTheSmallestPane() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let controller = fixture.controller, pane = fixture.local
        let split = controller.split.panes.splitView
        split.setPosition(300, ofDividerAt: 0)
        controller.go(.search("file", scope: pane.location), in: pane)
        await pane.search.task?.value
        await fixture.layout()
        let bar = try #require(pane.scopeBar)
        let scope = try bar.firstControl(NSSegmentedControl.self)
        try #require(scope.image(forSegment: 0) != nil)
        // Native symbol and bezel widths vary across macOS versions.
        for segment in 0..<scope.segmentCount { scope.setWidth(30, forSegment: segment) }
        await fixture.layout()
        #expect(abs(controller.sides[0].container.view.bounds.width - 300) <= 1)
        try fixture.checkSearchControls(in: bar)
        let buttons = try bar.controls(NSButton.self).filter { $0.imagePosition == .imageOnly }
        try #require(buttons.count == 2)
        for button in buttons { #expect(button.bounds.width >= 24) }

        split.setPosition(480, ofDividerAt: 0)
        await fixture.layout()
        try fixture.checkSearchControls(in: bar)
        let pixel = 1 / fixture.window.backingScaleFactor
        for button in buttons {
            #expect(abs(button.bounds.width - button.intrinsicContentSize.width) <= pixel)
        }
    }

    @Test func archiveProgressReturnsToItsTabAndAStaleStopCannotReachANewArchive() async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let controller = fixture.controller, owner = fixture.other
        let archive = fixture.files.url("first.zip"), next = fixture.files.url("second.zip")
        var stopped: [URL] = []
        owner.browser.showOpening(archive) { stopped.append(archive) }
        let stale = try fixture.action(in: owner)
        #expect(stale.title == String(localized: "Stop"))
        _ = try #require(controller.openPaneTab(at: fixture.files.url("other"), inSide: 1))
        #expect(owner.notices.bar == nil)
        owner.browser.showOpening(next) { stopped.append(next) }
        try #require(controller.showTab(owner))
        try await fixture.focus(fixture.local)
        _ = stale.sendAction(stale.action, to: stale.target)
        #expect(stopped.isEmpty)
        let stop = try fixture.action(in: owner)
        try #require(stop.sendAction(stop.action, to: stop.target))
        #expect(stopped == [next] && controller.pane === fixture.local)
        owner.browser.showOpening(nil, stop: nil)
        #expect(try fixture.action(in: owner).title == String(localized: "Disconnect"))
        #expect(fixture.local.notices.bar == nil)

        fixture.local.browser.showOpening(next, stop: nil)
        #expect(fixture.local.notices.bar != nil)
        fixture.local.browser.fetches.cancelAction()
        #expect(fixture.local.notices.bar == nil)
        #expect(controller.pane === fixture.local)
    }

    @Test func aTrashReadBelongsToOneVisitEvenWhenTheFolderComesBack() async throws {
        let first = PreviewReadGate<[Trash.Contents]>(), second = PreviewReadGate<[Trash.Contents]>()
        defer { [first, second].forEach { $0.finish(.success([])) } }
        var reads = 0, deliveries = 0
        let notices = PaneNotices {
            reads += 1
            return (try? await (reads == 1 ? first : second).read()) ?? []
        }
        let other = URL(filePath: "/Volumes/Fixture/.Trashes/777", directoryHint: .isDirectory)
        let contents = Trash.Contents(folder: other, disk: "Fixture", count: 2)
        notices.visit(Trash.home) { deliveries += 1 }
        let old = try #require(notices.trashRead)
        await first.waitUntilStarted()
        notices.visit(Trash.home) { Issue.record("Focus started a second read") }
        #expect(notices.trashRead == old)
        notices.tabWillHide()
        #expect(old.isCancelled)
        notices.visit(Trash.home) { deliveries += 1 }
        let current = try #require(notices.trashRead)
        await second.waitUntilStarted()
        first.finish(.success([contents]))
        await old.value
        #expect(deliveries == 0 && notices.otherTrashes == nil && notices.trashRead == current)
        second.finish(.success([contents]))
        await current.value
        #expect(deliveries == 1 && reads == 2 && notices.otherTrashes?.action == .show(other))
        notices.stop()
        #expect(notices.otherTrashes == nil)
    }

    @Test(arguments: [false, true])
    func withdrawingArchiveProgressCannotOverwriteASubsequentAction(fetch: Bool) async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let fetches = fixture.local.browser.fetches
        var performed: [String] = []
        fetches.onActionReplaced = { [weak fetches] in
            fetches?.afterReading({ "latest" }) { performed.append($0) }
        }
        if fetch {
            fetches.afterFetching([]) { performed.append("stale") }
        } else {
            fetches.afterReading({ "stale" }) { performed.append($0) }
        }
        await fetches.action?.value
        #expect(performed == ["latest"])
    }
}
