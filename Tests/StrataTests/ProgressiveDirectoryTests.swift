import AppKit
import Testing
import Synchronization
@testable import Strata
@testable import StrataFiles
@testable import StrataModel

@MainActor struct ProgressiveDirectoryTests {
    private func column(_ folder: URL, in view: NSView) -> ColumnPane? {
        if let pane = view as? ColumnPane, pane.folder.fileViewKey == folder.fileViewKey { return pane }
        for child in view.subviews { if let pane = column(folder, in: child) { return pane } }
        return nil
    }
    private func browser(_ reads: ControlledDirectoryBatches, environment: IndependentEnvironment, tags: TagStore? = nil,
                         showing: Bool = true) -> BrowserViewController {
        let owner = environment.services
        let services = BrowserServices.configured(transfers: owner.transfers, visits: owner.visits, windows: .headless,
            remote: owner.remote, containers: owner.containers, containerStore: owner.containerStore,
            clipboard: owner.clipboard, directories: reads.reader, tags: tags)
        let browser = BrowserViewController(services: services)
        if showing { browser.view.frame = NSRect(x: 0, y: 0, width: 1000, height: 700) }
        browser.setMode(.list, remember: false)
        return browser
    }

    @Test func insertionPlansRefuseChangedRowsReorderingAndDuplicates() throws {
        let tree = try TestTree("a", "b", "c", "d")
        let entries = try ["a", "b", "c", "d"].map { try #require(FileEntry(url: tree.url($0))) }
        #expect(FileInsertions.plan(from: [entries[1], entries[3]], to: entries) == IndexSet([0, 2]))
        #expect(FileInsertions.plan(from: entries, to: entries)?.isEmpty == true)
        #expect(FileInsertions.plan(from: entries, to: Array(entries.reversed())) == nil)
        #expect(FileInsertions.plan(from: [], to: [entries[0], entries[0]]) == nil)
        #expect(FileInsertions.plan(from: [entries[0]], to: [entries[0].with(kind: "Changed"), entries[1]]) == nil)
    }

    @Test(arguments: [false, true])
    func aListFirstShownBetweenBatchesStartsWithAllItsRowsAndTheRequestedSelection(staleRootCount: Bool) async throws {
        let tree = try TestTree("a", "b", "c")
        let entries = try ["a", "b", "c"].map { try #require(FileEntry(url: tree.url($0))) }
        let reads = ControlledDirectoryBatches()
        var started = reads.started.makeAsyncIterator()
        let environment = try IndependentEnvironment(directories: reads.reader)
        let browser = BrowserViewController(services: environment.services, makeOutline: OutlineUpdateProbe.init(copies:))
        defer { browser.stopBackgroundWork(); reads.stop(); withExtendedLifetime(environment) {} }
        let outline = try #require(browser.outlineView as? OutlineUpdateProbe)
        let initialReloads = outline.reloads
        browser.load(tree.root, selection: [entries[2].url])
        let work = try #require(browser.directoryReads.task)
        #expect(await started.next() == 0)
        let request = try #require(reads.requests.first)
        try await request.send([entries[2]])
        let chosen = try #require(browser.node(for: entries[2].url))
        try await request.send([entries[0]])
        #expect(!browser.isViewLoaded && outline.dataSource == nil)
        #expect(outline.reloads == initialReloads)
        #expect(outline.insertions.isEmpty && outline.batches.isEmpty)
        #expect(browser.topLevelEntries == [entries[0], entries[2]])

        browser.loadViewIfNeeded()
        #expect(outline.dataSource === browser && outline.numberOfRows == 2)
        #expect(outline.item(atRow: 1) as? FileNode === chosen)
        #expect(browser.selectedURLs == [chosen.url])
        let reloads = outline.reloads
        if staleRootCount { outline.reportedRootCount = 0 }
        try await request.send([entries[1]], complete: true)
        request.finish()
        await work.value
        if staleRootCount {
            #expect(outline.batches.isEmpty && outline.insertions.isEmpty && outline.reloads > reloads)
        } else {
            #expect(outline.batches == [2] && outline.insertions == [IndexSet(integer: 1)])
        }
        try #require(outline.numberOfRows == 3)
        #expect(outline.item(atRow: 2) as? FileNode === chosen)
        #expect(browser.selectedURLs == [chosen.url] && browser.pending.selection == nil)
        #expect(reads.requests.count == 1 && tree.snapshot() == ["a", "b", "c"])
    }

    @Test(arguments: [FolderGrouping.none, .fileExtension])
    func metadataReorderingOnlyMovesRowsInAnAttachedUngroupedList(_ grouping: FolderGrouping) throws {
        let tree = try TestTree("a.txt", "b.txt")
        let entries = try ["a.txt", "b.txt"].map { try #require(FileEntry(url: tree.url($0))) }
        let environment = try IndependentEnvironment()
        let browser = BrowserViewController(services: environment.services, makeOutline: OutlineUpdateProbe.init(copies:))
        defer { browser.stopBackgroundWork(); withExtendedLifetime(environment) {} }
        let outline = try #require(browser.outlineView as? OutlineUpdateProbe)
        browser.grouping = grouping
        browser.apply(entries, preservingState: false)
        let chosen = try #require(browser.node(for: entries[1].url))
        browser.ordering.choose(.init(key: .name, ascending: false), remember: false)
        browser.resortAfterMetadata()
        #expect(!browser.isViewLoaded && outline.batches.isEmpty && outline.moves.isEmpty)
        #expect(browser.rows.first === chosen)

        browser.loadViewIfNeeded()
        let headings = grouping == .none ? 0 : 1
        #expect(outline.numberOfRows == entries.count + headings)
        #expect(outline.item(atRow: headings) as? FileNode === chosen)
        browser.select([chosen.url])
        browser.ordering.choose(.init(key: .name, ascending: true), remember: false)
        browser.resortAfterMetadata()
        #expect(outline.moves == (grouping == .none ? [.init(from: 1, to: 0)] : []))
        #expect(outline.item(atRow: headings + 1) as? FileNode === chosen)
        #expect(browser.selectedURLs == [chosen.url])
        #expect(tree.snapshot() == ["a.txt", "b.txt"])
    }

    @Test func firstDisplayIncludesTagsThatArrivedBeforeTheViewCouldObserveThem() async throws {
        let tree = try TestTree("a", "b")
        let entries = try ["a", "b"].map { try #require(FileEntry(url: tree.url($0))) }
        let environment = try IndependentEnvironment(), reads = ControlledDirectoryBatches()
        let tags = TagStore(preferences: environment.preferences, copies: environment.services.copies, reader: { paths, _ in
            Dictionary(uniqueKeysWithValues: paths.map { ($0, [FinderTag(name: $0.hasSuffix("/a") ? "Z" : "A", color: 0)]) })
        })
        let browser = browser(reads, environment: environment, tags: tags, showing: false)
        defer { browser.stopBackgroundWork(); reads.stop(); withExtendedLifetime(environment) {} }
        browser.applySort(.tags, ascending: true, remember: false)
        browser.load(tree.root, selection: [entries[1].url])
        let work = try #require(browser.directoryReads.task)
        try await reads.atomic.request(for: tree.root).finish(.success(entries))
        await work.value
        await tags.settled()
        #expect(!browser.isViewLoaded && tags.cachedTags(for: entries[1].url).first?.name == "A")

        browser.loadViewIfNeeded()
        #expect(browser.topLevelEntries == entries.reversed())
        #expect((browser.outlineView.item(atRow: 0) as? FileNode)?.entry == entries[1])
        #expect(browser.selectedURLs == [entries[1].url] && reads.atomic.requests.count == 1)
        #expect(tree.snapshot() == ["a", "b"])
    }

    @Test func aHiddenTabFollowsItsOwnListingPreferencesOnlyUntilClosed() async throws {
        let tree = try TestTree("a", ".b")
        let entries = try ["a", ".b"].map { try #require(FileEntry(url: tree.url($0))) }
        let reads = ControlledDirectoryReads()
        let environment = try IndependentEnvironment(directories: reads.reader)
        let browser = BrowserViewController(services: environment.services)
        defer { browser.stopBackgroundWork(); reads.stop(); withExtendedLifetime(environment) {} }
        browser.load(tree.root)
        let initial = try #require(browser.directoryReads.task)
        try await reads.request(0).finish(.success([entries[0]]))
        await initial.value
        environment.preferences.showHidden = true
        let refresh = try #require(browser.directoryReads.task)
        let request = try await reads.request(1)
        #expect(request.showHidden)
        request.finish(.success(entries))
        await refresh.value
        #expect(!browser.isViewLoaded && browser.itemCount == 2)
        browser.stopBackgroundWork()
        environment.preferences.showHidden = false
        #expect(browser.directoryReads.task == nil && reads.requests.count == 2)
        #expect(tree.snapshot() == [".b", "a"])
    }

    @Test func initialBatchesKeepIdentityAndExplicitSelectionAndRefreshRemainsAtomic() async throws {
        let environment = try IndependentEnvironment(), tree = try TestTree("a", "b", "c")
        let entries = try ["a", "b", "c"].map { try #require(FileEntry(url: tree.url($0))) }
        let reads = ControlledDirectoryBatches(); defer { reads.stop() }
        var started = reads.started.makeAsyncIterator()
        let browser = browser(reads, environment: environment)
        browser.load(tree.root)
        let task = try #require(browser.directoryReads.task)
        #expect(await started.next() == 0)
        try await reads.requests[0].send([entries[1]])
        let node = try #require(browser.node(for: entries[1].url))
        #expect(browser.isLoaded && !browser.isLoadingFolder && browser.loading.hasPartialListing)
        browser.outlineView.selectAll(nil)
        try await reads.requests[0].send([entries[0]])
        #expect(browser.selectedURLs == [entries[1].url])
        #expect(browser.node(for: entries[1].url) === node)
        try await reads.requests[0].send([entries[2]], complete: true)
        reads.requests[0].finish()
        await task.value
        #expect(browser.allRows.map(\.entry.name) == ["a", "b", "c"])
        #expect(browser.selectedURLs == [entries[1].url] && !browser.loading.hasPartialListing)
        browser.refresh()
        let refreshing = try #require(browser.directoryReads.task)
        let atomic = try await reads.atomic.request(0)
        #expect(reads.requests.count == 1 && browser.allRows.count == 3)
        atomic.finish(.success(entries))
        await refreshing.value
        #expect(browser.node(for: entries[1].url) === node)
    }

    enum BackgroundResult: CaseIterable { case empty, unreadable, incomplete }

    @Test(arguments: BackgroundResult.allCases)
    func firstDisplayReflectsTheOutcomeOfABackgroundRead(_ outcome: BackgroundResult) async throws {
        let tree = try TestTree("one")
        let entry = try #require(FileEntry(url: tree.url("one")))
        let reads = ControlledDirectoryBatches()
        let environment = try IndependentEnvironment(directories: reads.reader)
        let browser = BrowserViewController(services: environment.services)
        defer { browser.stopBackgroundWork(); reads.stop(); withExtendedLifetime(environment) {} }
        browser.load(tree.root)
        let work = try #require(browser.directoryReads.task)
        var started = reads.started.makeAsyncIterator()
        #expect(await started.next() == 0)
        let request = try #require(reads.requests.first)
        switch outcome {
        case .empty:
            try await request.send([], complete: true)
            request.finish()
        case .unreadable:
            request.finish(CocoaError(.fileReadNoSuchFile))
        case .incomplete:
            try await request.send([entry])
            request.finish(CocoaError(.fileReadCorruptFile))
        }
        await work.value
        #expect(!browser.isViewLoaded)
        browser.loadViewIfNeeded()
        #expect(browser.isLoaded && browser.loading.hasPartialListing == (outcome == .incomplete))
        #expect((browser.loadError != nil) == (outcome != .empty))
        #expect(browser.emptyState.isHidden == (outcome == .incomplete))
        #expect(browser.outlineView.numberOfRows == (outcome == .incomplete ? 1 : 0))
        if outcome == .incomplete {
            #expect((browser.outlineView.item(atRow: 0) as? FileNode)?.entry == entry)
            #expect(browser.footer.text.contains(String(localized: "Listing incomplete")))
        }
        #expect(tree.snapshot() == ["one"])
    }

    @Test func aLargeNativeReloadKeepsTheChosenFileAndVisibleAnchorWhenEarlierRowsArrive() async throws {
        let environment = try IndependentEnvironment(), tree = try TestTree()
        let entries = (0..<9000).map { index in
            FileEntry(url: tree.root.appending(path: "b-\(index)"), values: URLResourceValues())
        }
        let earlier = FileEntry(url: tree.root.appending(path: "a"), values: URLResourceValues())
        #expect(FileInsertions.plan(from: entries, to: [earlier] + entries) == nil)
        let reads = ControlledDirectoryBatches(); defer { reads.stop() }
        var started = reads.started.makeAsyncIterator()
        let tags = TagStore(preferences: environment.preferences, copies: environment.services.copies, reader: { paths, _ in
            Dictionary(uniqueKeysWithValues: paths.map { ($0, []) })
        })
        let browser = browser(reads, environment: environment, tags: tags)
        let window = NSWindow(contentRect: browser.view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentViewController = browser
        defer { browser.stopBackgroundWork(); window.contentViewController = nil; window.close() }
        browser.load(tree.root)
        let task = try #require(browser.directoryReads.task)
        #expect(await started.next() == 0)
        try await reads.requests[0].send(entries)
        let selected = entries[4500].url
        browser.select([selected])
        browser.view.layoutSubtreeIfNeeded()
        let table = browser.outlineView
        let topRow = table.row(at: NSPoint(x: 1, y: table.visibleRect.minY + 1))
        let anchor = try #require((table.item(atRow: topRow) as? FileNode)?.url)
        try await reads.requests[0].send([earlier], complete: true)
        reads.requests[0].finish(); await task.value
        let newTop = table.row(at: NSPoint(x: 1, y: table.visibleRect.minY + 1))
        #expect((table.item(atRow: newTop) as? FileNode)?.url == anchor)
        #expect(browser.selectedURLs == [selected] && table.numberOfRows == 9001)
        #expect(browser.allRows.first?.entry == earlier)
    }

    @Test func aRevealWaitsForItsBatchAndPartialErrorsKeepTheRowsAndWarning() async throws {
        let environment = try IndependentEnvironment(), tree = try TestTree("a", "z")
        let a = try #require(FileEntry(url: tree.url("a"))), z = try #require(FileEntry(url: tree.url("z")))
        let reads = ControlledDirectoryBatches(); defer { reads.stop() }
        var started = reads.started.makeAsyncIterator()
        let browser = browser(reads, environment: environment)
        browser.load(tree.root, selection: [z.url])
        let task = try #require(browser.directoryReads.task)
        #expect(await started.next() == 0)
        try await reads.requests[0].send([a])
        #expect(browser.pending.selection == [z.url] && browser.selectedURLs.isEmpty)
        try await reads.requests[0].send([z])
        #expect(browser.selectedURLs == [z.url] && browser.pending.selection == nil)
        reads.requests[0].finish(CocoaError(.fileReadNoPermission))
        await task.value
        #expect(browser.allRows.count == 2 && browser.loadError != nil)
        #expect(browser.footer.text.contains(String(localized: "Listing incomplete")))
    }

    @Test func navigatingCancelsOldBatchesAndMalformedBatchesNeverPartiallyMutate() async throws {
        let environment = try IndependentEnvironment(), tree = try TestTree("first/a", "first/c", "second/b")
        let a = try #require(FileEntry(url: tree.url("first/a"))), b = try #require(FileEntry(url: tree.url("second/b")))
        let c = try #require(FileEntry(url: tree.url("first/c")))
        let reads = ControlledDirectoryBatches(); defer { reads.stop() }
        var started = reads.started.makeAsyncIterator()
        let browser = browser(reads, environment: environment)
        browser.load(tree.url("first"))
        let first = try #require(browser.directoryReads.task)
        #expect(await started.next() == 0)
        try await reads.requests[0].send([a])
        browser.load(tree.url("second"))
        #expect(await started.next() == 1)
        let current = try #require(browser.directoryReads.task)
        try await reads.requests[1].send([b])
        try await reads.requests[0].send([c])
        reads.requests[0].finish()
        await first.value
        #expect(browser.allRows.map(\.entry) == [b])
        await #expect(throws: (any Error).self) { try await reads.requests[1].send([a, b], complete: true) }
        reads.requests[1].finish(CocoaError(.coderReadCorrupt))
        await current.value
        #expect(browser.allRows.map(\.entry) == [b])
    }

    @Test func realEnumerationDeliversBeforeCompletionWithoutRecursingOrDuplicating() async throws {
        let environment = try IndependentEnvironment()
        let tree = try TestTree((0..<600).map { "file-\($0)" } + [".hidden", "folder/deep"])
        let batches = Mutex<[DirectoryLoader.Batch]>([])
        try await DirectoryLoader.stream(tree.root, showHidden: false, applications: .standard, copies: environment.services.copies) { batch in
            batches.withLock { $0.append(batch) }
        }
        let result = batches.withLock { $0 }
        #expect(result.count >= 2 && result.first?.complete == false && result.last?.complete == true)
        #expect(result.first?.entries.count == 256)
        let entries = result.flatMap(\.entries)
        #expect(entries.count == 601 && Set(entries.map(\.locationKey)).count == 601)
        #expect(!entries.contains { $0.name == ".hidden" || $0.name == "deep" })
    }

    @Test(arguments: [0, 1, 2, 3, 4]) func everyPresentationKeepsOnlyItsChosenFilesAsBatchesArrive(_ value: Int) async throws {
        let mode = try #require(BrowserViewMode(rawValue: value))
        let environment = try IndependentEnvironment(), tree = try TestTree("a", "b", "c")
        let entries = try ["a", "b", "c"].map { try #require(FileEntry(url: tree.url($0))) }
        let reads = ControlledDirectoryBatches(); defer { reads.stop() }
        var started = reads.started.makeAsyncIterator()
        let browser = browser(reads, environment: environment)
        browser.setMode(mode, remember: false)
        let window = NSWindow(contentRect: browser.view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentViewController = browser
        defer { browser.stopBackgroundWork(); window.contentViewController = nil; window.close() }
        browser.load(tree.root)
        let task = try #require(browser.directoryReads.task)
        #expect(await started.next() == 0)
        try await reads.requests[0].send(Array(entries.prefix(2)))
        browser.select(entries.prefix(2).map(\.url), scroll: false)
        try await reads.requests[0].send([entries[2]], complete: true)
        reads.requests[0].finish(); await task.value
        #expect(Set(browser.selectedURLs) == Set(entries.prefix(2).map(\.url)))
        browser.view.layoutSubtreeIfNeeded()
        let bitmap = try #require(browser.view.bitmapImageRepForCachingDisplay(in: browser.view.bounds))
        browser.view.cacheDisplay(in: browser.view.bounds, to: bitmap)
    }

    @Test func anExpandedFoldersPendingReadSurvivesLaterRootBatches() async throws {
        let tree = try TestTree("folder/child", "y", "z")
        let folder = try #require(FileEntry(url: tree.url("folder"))), z = try #require(FileEntry(url: tree.url("z")))
        let y = try #require(FileEntry(url: tree.url("y")))
        let child = try #require(FileEntry(url: tree.url("folder/child")))
        let reads = ControlledDirectoryBatches()
        var started = reads.started.makeAsyncIterator()
        let environment = try IndependentEnvironment(directories: reads.reader)
        let browser = BrowserViewController(services: environment.services, makeOutline: OutlineUpdateProbe.init(copies:))
        defer { browser.stopBackgroundWork(); reads.stop(); withExtendedLifetime(environment) {} }
        browser.loadViewIfNeeded()
        let outline = try #require(browser.outlineView as? OutlineUpdateProbe)
        browser.load(tree.root)
        let root = try #require(browser.directoryReads.task)
        #expect(await started.next() == 0)
        try await reads.requests[0].send([folder])
        let node = try #require(browser.node(for: folder.url))
        browser.outlineView.expandItem(node)
        let childRead = try await reads.atomic.request(0)
        let childWork = browser.loading.loadChildren(of: node, showHidden: false, applications: .standard) { _ in
            Issue.record("The expanded row lost its existing read")
        }
        try await reads.requests[0].send([z])
        childRead.finish(.success([child]))
        await childWork.value
        #expect(browser.node(for: folder.url) === node && node.children?.map(\.entry) == [child])
        browser.select([child.url])
        try #require(outline.numberOfRows == 3 && outline.numberOfChildren(ofItem: nil) == 2)
        try await reads.requests[0].send([y], complete: true)
        reads.requests[0].finish()
        await root.value
        #expect(outline.insertions == [IndexSet(integer: 1), IndexSet(integer: 1)])
        #expect(outline.numberOfRows == 4 && outline.isItemExpanded(node))
        #expect((outline.item(atRow: 2) as? FileNode)?.entry == y && browser.selectedURLs == [child.url])
        #expect(tree.snapshot() == ["folder/", "folder/child", "y", "z"])
    }

    @Test func deeperColumnsPublishBatchesWithoutLosingTheirOwnSelection() async throws {
        let environment = try IndependentEnvironment(), tree = try TestTree("folder/a", "folder/b")
        let folder = try #require(FileEntry(url: tree.url("folder")))
        let entries = try ["folder/a", "folder/b"].map { try #require(FileEntry(url: tree.url($0))) }
        let reads = ControlledDirectoryBatches(); defer { reads.stop() }
        var started = reads.started.makeAsyncIterator()
        let counts = Mutex<[String: Int]>([:])
        let tags = TagStore(preferences: environment.preferences, copies: environment.services.copies, reader: { paths, _ in
            counts.withLock { counts in for path in paths { counts[path, default: 0] += 1 } }
            return Dictionary(uniqueKeysWithValues: paths.map { ($0, []) })
        })
        let browser = browser(reads, environment: environment, tags: tags)
        browser.setMode(.columns, remember: false)
        browser.load(tree.root)
        let root = try #require(browser.directoryReads.task)
        #expect(await started.next() == 0)
        try await reads.requests[0].send([folder], complete: true)
        reads.requests[0].finish(); await root.value
        browser.select([folder.url], scroll: false)
        #expect(await started.next() == 1)
        let pane = try #require(column(folder.url, in: browser.columns.view))
        let childWork = try #require(pane.directoryReads.task)
        try await reads.requests[1].send([entries[0]])
        await tags.settled()
        #expect(pane.isLoaded && pane.hasPartialListing)
        pane.select([entries[0].url], scroll: false)
        try await reads.requests[1].send([entries[1]], complete: true)
        reads.requests[1].finish(); await childWork.value
        await tags.settled()
        #expect(pane.entries.count == 2 && !pane.hasPartialListing)
        #expect(browser.selectedURLs == [entries[0].url])
        #expect(entries.allSatisfy { entry in counts.withLock { $0[entry.locationKey] } == 1 })
        browser.stopBackgroundWork()
    }

    @Test(arguments: [false, true])
    func landingCallbacksCannotPublishTheOldBatchAfterNavigating(complete: Bool) async throws {
        let environment = try IndependentEnvironment(), tree = try TestTree("first/a", "second/b")
        let a = try #require(FileEntry(url: tree.url("first/a"))), b = try #require(FileEntry(url: tree.url("second/b")))
        let reads = ControlledDirectoryBatches(); defer { reads.stop() }
        var started = reads.started.makeAsyncIterator()
        let browser = browser(reads, environment: environment)
        let observer = BrowserContentObserver { _ in }
        var replacement: Task<Void, Never>?
        observer.onLanding = { browser in
            guard browser.directory?.fileViewKey == tree.url("first").fileViewKey else { return }
            browser.load(tree.url("second"))
            replacement = browser.directoryReads.task
            browser.folderChanged()
        }
        defer { browser.stopBackgroundWork(); withExtendedLifetime((observer, environment)) {} }
        browser.delegate = observer
        browser.load(tree.url("first"))
        let first = try #require(browser.directoryReads.task)
        #expect(await started.next() == 0)
        try await reads.requests[0].send([a], complete: complete)
        reads.requests[0].finish()
        await first.value
        #expect(browser.node(for: a.url) == nil)
        #expect(browser.watching.folder == tree.url("second"))
        let next = try #require(replacement)
        try #require(browser.directoryReads.task == next && !next.isCancelled)
        #expect(await started.next() == 1)
        try await reads.requests[1].send([b], complete: true)
        reads.requests[1].finish()
        await next.value
        #expect(browser.allRows.map(\.entry) == [b])
        // The change belonged to the new read. Only its delivery starts the follow-up.
        let followUp = try #require(browser.directoryReads.task)
        try await reads.atomic.request(for: tree.url("second")).finish(.success([b]))
        await followUp.value
        #expect(browser.allRows.map(\.entry) == [b])
        #expect(reads.atomic.requests.count == 1 && browser.directoryReads.task == nil)
        #expect(tree.snapshot() == ["first/", "first/a", "second/", "second/b"])
    }

    @Test(arguments: [false, true])
    func aRedirectedReadOwnsItsWatchAndOneFollowUpUntilClosed(closeOnLanding: Bool) async throws {
        let tree = try TestTree("files/a", "files/b", "link -> files")
        let folder = tree.url("files")
        let entries = try ["files/a", "files/b"].map { try #require(FileEntry(url: tree.url($0))) }
        let reads = ControlledDirectoryBatches(), reader = reads.reader
        let redirected = DirectoryReader(listing: reader.read, batches: { _, hidden, applications, receive in
            try await reader.batches(folder, showHidden: hidden, applications: applications, receive: receive)
        })
        let environment = try IndependentEnvironment(directories: redirected)
        let browser = BrowserViewController(services: environment.services)
        let observer = BrowserContentObserver { _ in }
        if closeOnLanding { observer.onLanding = { $0.stopBackgroundWork() } }
        browser.delegate = observer
        defer { browser.stopBackgroundWork(); reads.stop(); withExtendedLifetime((environment, observer)) {} }
        var started = reads.started.makeAsyncIterator()
        browser.load(tree.url("link"), selection: [tree.url("link/b")])
        let initial = try #require(browser.directoryReads.task)
        #expect(await started.next() == 0)
        let request = try #require(reads.requests.first)
        try await request.send([entries[0]])
        try await request.send([entries[1]], complete: true)
        request.finish()
        await initial.value
        if closeOnLanding {
            #expect(initial.isCancelled && browser.watching.folder == nil && browser.directoryReads.task == nil)
            #expect(browser.nodes.isEmpty && browser.pending.selection == nil && reads.atomic.requests.isEmpty)
        } else {
            #expect(!initial.isCancelled && browser.watching.folder == folder && browser.topLevelEntries == entries)
            let followUp = try #require(browser.directoryReads.task)
            let refresh = try await reads.atomic.request(for: folder)
            refresh.finish(.success(entries))
            await followUp.value
            #expect(!browser.isViewLoaded && reads.atomic.requests.count == 1 && browser.directoryReads.task == nil)
            browser.loadViewIfNeeded()
            #expect(browser.selectedURLs == [entries[1].url])
        }
        #expect(tree.snapshot() == ["files/", "files/a", "files/b", "link -> files"])
    }

    @Test func typingDuringLandingWaitsForTheDestinationRows() async throws {
        let environment = try IndependentEnvironment(), tree = try TestTree("first/disc", "second/display", "second/other")
        let old = try #require(FileEntry(url: tree.url("first/disc")))
        let match = try #require(FileEntry(url: tree.url("second/display")))
        let other = try #require(FileEntry(url: tree.url("second/other")))
        let reads = ControlledDirectoryBatches()
        var started = reads.started.makeAsyncIterator()
        let browser = browser(reads, environment: environment)
        defer { reads.stop(); browser.stopBackgroundWork() }
        browser.load(tree.url("first"))
        #expect(await started.next() == 0)
        try await reads.requests[0].send([old], complete: true)
        reads.requests[0].finish()
        await browser.directoryReads.task?.value

        let observer = BrowserContentObserver { _ in }
        observer.onLanding = { browser in
            #expect(browser.handle(.type("i")))
            #expect(browser.filtering.typed == "di" && browser.filter.isEmpty)
            #expect(browser.selectedURLs.isEmpty)
        }
        browser.delegate = observer
        browser.load(tree.url("second"))
        #expect(browser.handle(.type("d")))
        #expect(await started.next() == 1)
        try await reads.requests[1].send([other, match], complete: true)
        reads.requests[1].finish()
        await browser.directoryReads.task?.value
        #expect(browser.filter == "di" && browser.selectedURLs == [match.url])
        #expect(tree.snapshot() == ["first/", "first/disc", "second/", "second/display", "second/other"])
        withExtendedLifetime(observer) {}
    }

    @Test(arguments: [false, true])
    func earlyTypingSelectsTheFirstMatchingBatchOnlyOnce(largeFolder: Bool) async throws {
        let environment = try IndependentEnvironment(), tree = try TestTree("z.zip", "a.zip")
        let first = try #require(FileEntry(url: tree.url("z.zip")))
        let later = try #require(FileEntry(url: tree.url("a.zip")))
        let count = largeFolder ? BrowserFiltering.matchedAwayAbove + 1 : 1
        let unrelated = (0..<count).map {
            FileEntry(url: tree.root.appending(path: "item-\($0)"), values: URLResourceValues())
        }
        let reads = ControlledDirectoryBatches()
        var started = reads.started.makeAsyncIterator()
        let browser = browser(reads, environment: environment)
        defer { reads.stop(); browser.stopBackgroundWork() }
        browser.load(tree.root)
        let task = try #require(browser.directoryReads.task)
        #expect(await started.next() == 0)
        #expect(browser.handle(.type("zip")))
        let request = reads.requests[0]
        try await request.send(unrelated)
        await browser.filtering.matching?.task.value
        #expect(browser.filter == "zip" && browser.visibleRows.isEmpty)
        try await request.send([first])
        await browser.filtering.matching?.task.value
        #expect(browser.selectedURLs == [first.url])
        browser.select([])
        try await request.send([later], complete: true)
        request.finish()
        await task.value
        await browser.filtering.matching?.task.value
        #expect(Set(browser.visibleRows.map(\.url)) == [first.url, later.url])
        #expect(browser.selectedURLs.isEmpty)
        #expect(tree.snapshot() == ["a.zip", "z.zip"])
    }

    @Test func largeFilteredBatchesAreMatchedOffThreadAndKeepTheLatestSelection() async throws {
        let environment = try IndependentEnvironment()
        let names = (0..<BrowserFiltering.matchedAwayAbove + 10).map { "item-\($0).txt" } + ["a.zip", "z.zip"]
        let tree = try TestTree(names)
        let entries = try names.map { try #require(FileEntry(url: tree.url($0))) }
        let reads = ControlledDirectoryBatches(); defer { reads.stop() }
        var started = reads.started.makeAsyncIterator()
        let browser = browser(reads, environment: environment)
        browser.load(tree.root)
        let task = try #require(browser.directoryReads.task)
        #expect(await started.next() == 0)
        try await reads.requests[0].send(Array(entries.dropLast()))
        browser.setFilter("zip")
        await browser.filtering.matching?.task.value
        let selected = tree.url("a.zip")
        browser.select([selected], scroll: false)
        var observedReplacement = false
        let observer = BrowserContentObserver { browser in
            guard !observedReplacement, browser.topLevelEntries.count == entries.count else { return }
            observedReplacement = true
            #expect(browser.filtering.matching != nil)
            #expect(browser.visibleRows.count == 1)
        }
        browser.delegate = observer
        try await reads.requests[0].send([try #require(entries.last)])
        await browser.filtering.matching?.task.value
        #expect(observedReplacement)
        #expect(Set(browser.visibleRows.map(\.entry.name)) == ["a.zip", "z.zip"])
        #expect(browser.selectedURLs == [selected] && browser.filter == "zip")
        try await reads.requests[0].send([], complete: true)
        reads.requests[0].finish(); await task.value
        await browser.filtering.matching?.task.value
        #expect(browser.selectedURLs == [selected] && browser.visibleRows.count == 2)
        withExtendedLifetime(observer) {}
    }

    @Test func arrivingBatchesReadOnlyNewMetadataAndAnExplicitRefreshRereadsTheFolder() async throws {
        let environment = try IndependentEnvironment(), tree = try TestTree("a", "b", "c")
        let entries = try ["a", "b", "c"].map { try #require(FileEntry(url: tree.url($0))) }
        let counts = Mutex<[String: Int]>([:])
        let tags = TagStore(preferences: environment.preferences, copies: environment.services.copies, reader: { paths, _ in
            counts.withLock { counts in for path in paths { counts[path, default: 0] += 1 } }
            return Dictionary(uniqueKeysWithValues: paths.map { ($0, []) })
        })
        let reads = ControlledDirectoryBatches(); defer { reads.stop() }
        var started = reads.started.makeAsyncIterator()
        let browser = browser(reads, environment: environment, tags: tags)
        browser.load(tree.root)
        let task = try #require(browser.directoryReads.task)
        #expect(await started.next() == 0)
        for entry in entries {
            try await reads.requests[0].send([entry])
            await tags.settled()
        }
        try await reads.requests[0].send([], complete: true)
        reads.requests[0].finish(); await task.value
        await tags.settled()
        #expect(counts.withLock { $0 } == Dictionary(uniqueKeysWithValues: entries.map { ($0.locationKey, 1) }))
        browser.refresh()
        let refresh = try #require(browser.directoryReads.task)
        try await reads.atomic.request(0).finish(.success(entries))
        await refresh.value; await tags.settled()
        #expect(counts.withLock { $0 } == Dictionary(uniqueKeysWithValues: entries.map { ($0.locationKey, 2) }))
    }
}

/// Record attempts to update an unwired outline without letting AppKit throw through the read task.
@MainActor private final class OutlineUpdateProbe: FileOutlineView {
    private(set) var reloads = 0
    private(set) var batches: [Int] = []
    private(set) var insertions: [IndexSet] = []
    private(set) var moves: [BrowserRowMoves.Move] = []

    // Simulate a stale root count when deciding how to update. AppKit itself always gets the real tree.
    var reportedRootCount: Int?

    override func numberOfChildren(ofItem item: Any?) -> Int {
        if item == nil, let reportedRootCount { return reportedRootCount }
        return super.numberOfChildren(ofItem: item)
    }

    override func reloadData() {
        reportedRootCount = nil
        reloads += 1
        super.reloadData()
    }

    override func beginUpdates() {
        reportedRootCount = nil
        batches.append(dataSource?.outlineView?(self, numberOfChildrenOfItem: nil) ?? 0)
        guard dataSource != nil else { return }
        super.beginUpdates()
    }

    override func endUpdates() {
        guard dataSource != nil else { return }
        super.endUpdates()
    }

    override func insertItems(at indexes: IndexSet, inParent parent: Any?, withAnimation animationOptions: NSTableView.AnimationOptions = []) {
        insertions.append(indexes)
        guard dataSource != nil else { return }
        super.insertItems(at: indexes, inParent: parent, withAnimation: animationOptions)
    }

    override func moveItem(at fromIndex: Int, inParent oldParent: Any?, to toIndex: Int, inParent newParent: Any?) {
        moves.append(.init(from: fromIndex, to: toIndex))
        guard dataSource != nil else { return }
        super.moveItem(at: fromIndex, inParent: oldParent, to: toIndex, inParent: newParent)
    }
}
