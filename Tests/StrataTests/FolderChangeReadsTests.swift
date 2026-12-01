import AppKit
import Testing
@testable import Strata
@testable import StrataFiles

/// A change a folder's watcher reports while the folder is read waits for that read: it's shown, and one more read
/// follows it, however many changes arrived meanwhile. Anything that replaces or ends the read drops what follows it.
@MainActor struct FolderChangeReadsTests {
    private func browser(_ reads: ControlledDirectoryReads, mode: BrowserViewMode = .list) throws -> (BrowserViewController, IndependentEnvironment) {
        let environment = try IndependentEnvironment(directories: reads.reader)
        let browser = BrowserViewController(services: environment.services)
        browser.view.frame = NSRect(x: 0, y: 0, width: 1000, height: 700)
        browser.setMode(mode, remember: false)
        return (browser, environment)
    }

    private func entries(_ tree: TestTree, _ paths: String...) throws -> [FileEntry] {
        try paths.map { try #require(FileEntry(url: tree.url($0))) }
    }

    private func requests(of folder: URL, in reads: ControlledDirectoryReads) -> Int {
        reads.requests.filter { $0.folder.standardizedFileURL.fileViewKey == folder.standardizedFileURL.fileViewKey }.count
    }

    @Test(arguments: [BrowserViewMode.list, .columns])
    func changesDuringAReadWaitForItAndShareOneReadAfterIt(mode: BrowserViewMode) async throws {
        let tree = try TestTree("a.txt", "b.txt")
        let listed = try entries(tree, "a.txt", "b.txt")
        let reads = ControlledDirectoryReads()
        let (browser, environment) = try browser(reads, mode: mode)
        defer { browser.stopBackgroundWork(); reads.stop() }
        browser.load(tree.root)
        let opening = try #require(browser.directoryReads.task)
        try await reads.request(0).finish(.success([listed[0]]))
        await opening.value

        browser.folderChanged()
        let underWay = try #require(browser.directoryReads.task)
        let read = try await reads.request(1)
        for _ in 0..<3 { browser.folderChanged() }
        #expect(browser.directoryReads.task == underWay && !underWay.isCancelled && reads.requests.count == 2)
        read.finish(.success(listed))
        await underWay.value
        // The read under way is shown before the one that follows it starts.
        #expect(browser.topLevelEntries.map(\.url) == listed.map(\.url))
        let followUp = try #require(browser.directoryReads.task)
        #expect(followUp != underWay)
        try await reads.request(2).finish(.success(listed))
        await followUp.value
        try #require(browser.directoryReads.task == nil && reads.requests.count == 3)

        // A change once nothing is read is read at once.
        browser.folderChanged()
        let next = try #require(browser.directoryReads.task)
        try await reads.request(3).finish(.success([listed[1]]))
        await next.value
        #expect(browser.topLevelEntries.map(\.url) == [listed[1].url] && reads.requests.count == 4)
        withExtendedLifetime(environment) {}
        #expect(tree.snapshot() == ["a.txt", "b.txt"])
    }

    enum HeldRead: CaseIterable { case changed, reload }
    enum Interruption: CaseIterable { case navigating, reloading, showingResults, closing }

    @Test(arguments: HeldRead.allCases, Interruption.allCases)
    func whatFollowsAReadBelongsToThatRead(held: HeldRead, interruption: Interruption) async throws {
        let tree = try TestTree("first/a.txt", "first/late.txt", "second/b.txt")
        let a = try #require(FileEntry(url: tree.url("first/a.txt"))), b = try #require(FileEntry(url: tree.url("second/b.txt")))
        let late = try #require(FileEntry(url: tree.url("first/late.txt")))
        let reads = ControlledDirectoryReads()
        let (browser, environment) = try browser(reads)
        defer { browser.stopBackgroundWork(); reads.stop() }
        browser.load(tree.url("first"))
        let opening = try #require(browser.directoryReads.task)
        try await reads.request(0).finish(.success([a]))
        await opening.value

        if held == .changed { browser.folderChanged() } else { browser.reloadFolder(nil) }
        let replaced = try #require(browser.directoryReads.task)
        let stale = try await reads.request(1)
        browser.folderChanged()
        switch interruption {
        case .navigating: browser.load(tree.url("second"))
        case .reloading: browser.reloadFolder(nil)
        case .showingResults: browser.showResults([b], total: 1)
        case .closing: browser.stopBackgroundWork()
        }
        let replacement = browser.directoryReads.task
        stale.finish(.success([a, late]))
        await replaced.value
        #expect(replaced.isCancelled)
        var next = 2
        if let replacement {
            try await reads.request(next).finish(.success(interruption == .navigating ? [b] : [a]))
            await replacement.value
            next += 1
        }
        #expect(!browser.topLevelEntries.contains { $0.url == late.url })
        // Nothing reads the folder after the replaced read, nor after the read the pane makes next.
        try #require(browser.directoryReads.task == nil && reads.requests.count == next)
        browser.load(tree.url("second"))
        let following = try #require(browser.directoryReads.task)
        try await reads.request(next).finish(.success([b]))
        await following.value
        #expect(browser.directoryReads.task == nil && reads.requests.count == next + 1)
        #expect(browser.topLevelEntries.map(\.url) == [b.url])
        withExtendedLifetime(environment) {}
        #expect(tree.snapshot() == ["first/", "first/a.txt", "first/late.txt", "second/", "second/b.txt"])
    }

    @Test func aDeeperColumnsChangesDuringItsReadShareOneReadAfterIt() async throws {
        let tree = try TestTree("folder/a.txt", "folder/b.txt", "folder/late.txt")
        let listed = try entries(tree, "folder/a.txt", "folder/b.txt")
        let late = try #require(FileEntry(url: tree.url("folder/late.txt")))
        let reads = ControlledDirectoryReads()
        defer { reads.stop() }
        let environment = try IndependentEnvironment()
        let controller = ColumnBrowserViewController(
            directoryReader: reads.reader, preferences: try Prefs.isolated(), thumbnails: environment.services.thumbnails,
            itemInfo: environment.services.itemInfo, copies: environment.services.copies,
            clipboard: environment.services.clipboard, statuses: try .isolated(), names: FolderNames(read: FolderNames.read))
        let order = ColumnBrowserViewController.defaultOrder(for: controller.preferences)
        let pane = ColumnPane(folder: tree.url("folder"), controller: controller)
        defer { pane.tearDown() }
        pane.load(showHidden: false, order: order)
        let opening = try #require(pane.directoryReads.task)
        try await reads.request(0).finish(.success([listed[0]]))
        await opening.value

        pane.folderChanged()
        let underWay = try #require(pane.directoryReads.task)
        let read = try await reads.request(1)
        for _ in 0..<3 { pane.folderChanged() }
        #expect(pane.directoryReads.task == underWay && !underWay.isCancelled && reads.requests.count == 2)
        read.finish(.success(listed))
        await underWay.value
        #expect(pane.entries.map(\.url) == listed.map(\.url))
        let followUp = try #require(pane.directoryReads.task)
        try await reads.request(2).finish(.success(listed))
        await followUp.value
        try #require(pane.directoryReads.task == nil && reads.requests.count == 3)

        // Read again as asked (hidden files shown, say): what followed the replaced read goes with it.
        pane.folderChanged()
        let replaced = try #require(pane.directoryReads.task)
        let stale = try await reads.request(3)
        pane.folderChanged()
        pane.load(showHidden: true, order: order)
        let current = try #require(pane.directoryReads.task)
        stale.finish(.success([late]))
        await replaced.value
        try await reads.request(4).finish(.success(listed))
        await current.value
        #expect(pane.entries.map(\.url) == listed.map(\.url))
        try #require(pane.directoryReads.task == nil && reads.requests.count == 5)

        // A column taken away drops it too.
        pane.folderChanged()
        let removed = try #require(pane.directoryReads.task)
        let unwanted = try await reads.request(5)
        pane.folderChanged()
        pane.tearDown()
        unwanted.finish(.success([late]))
        await removed.value
        #expect(pane.entries.map(\.url) == listed.map(\.url))
        #expect(pane.directoryReads.task == nil && reads.requests.count == 6)
        withExtendedLifetime(environment) {}
        #expect(tree.snapshot() == ["folder/", "folder/a.txt", "folder/b.txt", "folder/late.txt"])
    }

    @Test func anExpandedFoldersChangesDuringItsReadShareOneReadAfterIt() async throws {
        let tree = try TestTree("folder/a.txt", "folder/b.txt", "folder/late.txt")
        let folder = try #require(FileEntry(url: tree.url("folder")))
        let listed = try entries(tree, "folder/a.txt", "folder/b.txt")
        let late = try #require(FileEntry(url: tree.url("folder/late.txt")))
        let reads = ControlledDirectoryReads()
        let (browser, environment) = try browser(reads)
        defer { browser.stopBackgroundWork(); reads.stop() }
        browser.load(tree.root)
        let opening = try #require(browser.directoryReads.task)
        try await reads.request(0).finish(.success([folder]))
        await opening.value
        let node = try #require(browser.node(for: folder.url))
        browser.outlineView.expandItem(node)
        let first = try await reads.request(1)
        let expanding = browser.loading.loadChildren(of: node, showHidden: false, applications: .standard) { _ in }
        first.finish(.success([listed[0]]))
        await expanding.value
        try #require(node.children?.map(\.url) == [listed[0].url])

        browser.expandedFolderChanged(node)
        let read = try await reads.request(2)
        let underWay = browser.loading.loadChildren(of: node, showHidden: false, applications: .standard) { _ in }
        for _ in 0..<3 { browser.expandedFolderChanged(node) }
        #expect(!underWay.isCancelled && reads.requests.count == 3)
        read.finish(.success(listed))
        await underWay.value
        #expect(node.children?.map(\.url) == listed.map(\.url))
        let followUp = try await reads.request(3)
        #expect(reads.requests.count == 4)
        let following = browser.loading.loadChildren(of: node, showHidden: false, applications: .standard) { _ in }
        followUp.finish(.success(listed))
        await following.value
        #expect(reads.requests.count == 4)

        // Collapsing the folder drops what follows its read.
        browser.expandedFolderChanged(node)
        let unwanted = try await reads.request(4)
        let collapsed = browser.loading.loadChildren(of: node, showHidden: false, applications: .standard) { _ in }
        browser.expandedFolderChanged(node)
        browser.outlineView.collapseItem(node)
        unwanted.finish(.success([late]))
        await collapsed.value
        #expect(collapsed.isCancelled && node.children?.map(\.url) == listed.map(\.url))
        #expect(reads.requests.count == 5)
        withExtendedLifetime(environment) {}
        #expect(tree.snapshot() == ["folder/", "folder/a.txt", "folder/b.txt", "folder/late.txt"])
    }

    /// Expanded folders are read again with the folder they're in: their own watchers see entries come and go, but not
    /// a file changed in place, a folder made again under its name or a read that failed.
    @Test func aWatchersRefreshReadsEveryExpandedFolderAgain() async throws {
        let tree = try TestTree("read/a.txt", "failed/a.txt", "changing/a.txt", "changing/b.txt")
        let roots = try entries(tree, "read", "failed", "changing")
        let reads = ControlledDirectoryReads()
        let (browser, environment) = try browser(reads)
        defer { browser.stopBackgroundWork(); reads.stop() }
        browser.load(tree.root)
        let opening = try #require(browser.directoryReads.task)
        try await reads.request(0).finish(.success(roots))
        await opening.value
        var nodes: [FileNode] = []
        for root in roots {
            let node = try #require(browser.node(for: root.url))
            nodes.append(node)
            browser.outlineView.expandItem(node)
            let read = try await reads.request(for: root.url)
            let work = browser.loading.loadChildren(of: node, showHidden: false, applications: .standard) { _ in }
            let listed = try entries(tree, root.name + "/a.txt")
            read.finish(root.name == "failed" ? .failure(CocoaError(.fileReadNoPermission)) : .success(listed))
            await work.value
        }
        await browser.expandedWatches.settled()
        let failed = nodes[1], changing = nodes[2]
        try #require(failed.children?.isEmpty == true && !browser.hasUnwatchedExpandedFolders)
        // A change in one of them is being read, and another arrives, when the folder they're in changes too.
        browser.expandedFolderChanged(changing)
        let stale = try await reads.request(for: tree.url("changing"))
        let staleWork = browser.loading.loadChildren(of: changing, showHidden: false, applications: .standard) { _ in }
        browser.expandedFolderChanged(changing)

        browser.folderChanged()
        let refresh = try #require(browser.directoryReads.task)
        #expect(staleWork.isCancelled)
        stale.finish(.success(try entries(tree, "changing/a.txt")))
        await staleWork.value
        try await reads.request(for: tree.root).finish(.success(roots))
        await refresh.value
        for (root, node) in zip(roots, nodes) {
            let read = try await reads.request(for: root.url)
            let work = browser.loading.loadChildren(of: node, showHidden: false, applications: .standard) { _ in }
            read.finish(.success(try root.name == "changing" ? entries(tree, "changing/a.txt", "changing/b.txt")
                                                             : entries(tree, root.name + "/a.txt")))
            await work.value
        }
        #expect(failed.children?.map(\.entry.name) == ["a.txt"])
        #expect(changing.children?.map(\.entry.name) == ["a.txt", "b.txt"])
        #expect(requests(of: tree.url("read"), in: reads) == 2 && requests(of: tree.url("failed"), in: reads) == 2)
        #expect(requests(of: tree.url("changing"), in: reads) == 3 && reads.requests.count == 9)
        withExtendedLifetime(environment) {}
        #expect(tree.snapshot() == ["changing/", "changing/a.txt", "changing/b.txt", "failed/", "failed/a.txt", "read/", "read/a.txt"])
    }

    @Test func aLateReadOfAnExpandedFolderNeverReachesTheRowThatReplacedIt() async throws {
        let tree = try TestTree("folder/a.txt", "folder/late.txt")
        let folder = try #require(FileEntry(url: tree.url("folder")))
        let reads = ControlledDirectoryReads()
        let (browser, environment) = try browser(reads)
        defer { browser.stopBackgroundWork(); reads.stop() }
        browser.load(tree.root)
        let opening = try #require(browser.directoryReads.task)
        try await reads.request(0).finish(.success([folder]))
        await opening.value
        let node = try #require(browser.node(for: folder.url))
        browser.outlineView.expandItem(node)
        let lateRead = try await reads.request(1)
        let late = browser.loading.loadChildren(of: node, showHidden: false, applications: .standard) { _ in }
        for listing in [[], [folder]] {
            browser.folderChanged()
            let refresh = try #require(browser.directoryReads.task)
            try await reads.request(for: tree.root).finish(.success(listing))
            await refresh.value
        }
        let replacement = try #require(browser.node(for: folder.url))
        #expect(replacement !== node && late.isCancelled)
        lateRead.finish(.success([try #require(FileEntry(url: tree.url("folder/late.txt")))]))
        await late.value
        #expect(replacement.children == nil && node.children == nil && browser.outlineView.numberOfRows == 1)
        withExtendedLifetime(environment) {}
        #expect(tree.snapshot() == ["folder/", "folder/a.txt", "folder/late.txt"])
    }

    @Test func aWatchersRefreshInColumnsLeavesADeeperColumnToItsOwnWatcher() async throws {
        let tree = try TestTree("folder/a.txt", "folder/b.txt", "name.txt")
        let roots = try entries(tree, "folder", "name.txt")
        let listed = try entries(tree, "folder/a.txt", "folder/b.txt")
        let reads = ControlledDirectoryReads()
        let (browser, environment) = try browser(reads, mode: .columns)
        defer { browser.stopBackgroundWork(); reads.stop() }
        browser.load(tree.root)
        let opening = try #require(browser.directoryReads.task)
        try await reads.request(0).finish(.success(roots))
        await opening.value
        browser.select([listed[0].url])
        let pane = try #require(views(browser.columns.view, of: ColumnPane.self).first { $0.folder.fileViewKey == roots[0].url.fileViewKey })
        let column = try #require(pane.directoryReads.task)
        try await reads.request(1).finish(.success([listed[0]]))
        await column.value
        #expect(browser.selectedURLs == [listed[0].url])

        browser.folderChanged()
        let refresh = try #require(browser.directoryReads.task)
        try await reads.request(2).finish(.success(roots))
        await refresh.value
        #expect(pane.directoryReads.task == nil && reads.requests.count == 3)
        #expect(pane.superview != nil && pane.entries.map(\.url) == [listed[0].url])
        #expect(browser.selectedURLs == [listed[0].url])

        pane.folderChanged()
        let own = try #require(pane.directoryReads.task)
        try await reads.request(3).finish(.success(listed))
        await own.value
        #expect(pane.entries.map(\.url) == listed.map(\.url) && reads.requests.count == 4)
        withExtendedLifetime(environment) {}
        #expect(tree.snapshot() == ["folder/", "folder/a.txt", "folder/b.txt", "name.txt"])
    }

    private func views<T: NSView>(_ view: NSView, of type: T.Type) -> [T] {
        (view as? T).map { [$0] } ?? view.subviews.flatMap { views($0, of: type) }
    }
}
