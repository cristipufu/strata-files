import AppKit
import Testing
@testable import Strata
@testable import StrataFiles
@testable import StrataModel

@MainActor struct DirectoryIdentityTests {
    nonisolated private static func distinctFiles(in directory: URL) -> [FileEntry] {
        // Both ExFAT and HFS+ can return these two names from a single directory.
        ["\u{212B}.txt", "\u{00C5}.txt"].enumerated().map { index, name in
            FileEntry(url: directory.appending(path: name), name: name, isDirectory: false, isPackage: false,
                      isHidden: false, isSymlink: false, isVolume: false, size: Int64(index + 1),
                      modified: nil, created: nil, added: nil, kind: "Document", contentType: nil)
        }
    }

    @Test(arguments: [false, true])
    func repeatedPathsFailBeforeAnAtomicListingReachesTheOutline(_ sortBeforeDelivery: Bool) async throws {
        let files = try TestTree("a", "ab", "a.txt", "elsewhere/a")
        let before = files.snapshot()
        let entries = try ["a", "ab", "a.txt", "elsewhere/a"].map { try #require(FileEntry(url: files.url($0))) }
        let reads = ControlledDirectoryReads()
        defer { reads.stop() }
        let session = DirectoryReadSession(reader: reads.reader)
        let order = BrowserOrdering.Snapshot(choice: .init(key: .name, ascending: true), foldersFirst: true)
        var delivered: [[FileEntry]] = []
        var failures: [CocoaError.Code] = []
        let snapshots = [entries, entries + [entries[0].with(kind: "Changed")], entries]
        for (index, snapshot) in snapshots.enumerated() {
            let read = session.load(files.root, showHidden: false, applications: .standard,
                                    sortedBy: sortBeforeDelivery ? order : nil) { result, _ in
                switch result {
                case .success(let listing): delivered.append(listing.entries)
                case .failure(let error):
                    if let code = (error as? CocoaError)?.code { failures.append(code) }
                    else { Issue.record("Unexpected listing error") }
                }
            }
            try await reads.request(index).finish(.success(snapshot))
            await read.value
        }
        #expect(failures == [.coderReadCorrupt])
        #expect(delivered.map { Set($0) } == [Set(entries), Set(entries)])
        #expect(files.snapshot() == before)
    }

    @Test func aRefreshReusesEachRowOnlyForItsExactFile() throws {
        let files = try TestTree("untouched")
        let entries = Self.distinctFiles(in: files.root)
        try #require(entries[0].url != entries[1].url)
        try #require(entries[0].locationKey == entries[1].locationKey)
        let listing = BrowserListing()
        listing.replace(entries, preservingNodes: false, sort: { _ in })
        let first = listing.rows[0], second = listing.rows[1]
        listing.replace(entries.reversed(), preservingNodes: true, sort: { _ in })
        #expect(listing.rows[0] === second)
        #expect(listing.rows[1] === first)
        #expect(listing.node(for: entries[0].url) === first)
        #expect(listing.node(for: entries[1].url) === second)
        #expect(first.url == entries[0].url)
        #expect(second.url == entries[1].url)
        #expect(files.snapshot() == ["untouched"])
    }

    @Test(arguments: [BrowserViewMode.list, .grid, .columns, .gallery, .treemap])
    func equivalentNamesKeepTheirOwnSelectionThroughRefreshAndResults(_ mode: BrowserViewMode) async throws {
        let files = try TestTree("untouched")
        let entries = Self.distinctFiles(in: files.root)
        let environment = try IndependentEnvironment(directories: DirectoryReader { _, _, _ in entries })
        let browser = BrowserViewController(services: environment.services)
        browser.view.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        browser.setMode(mode, remember: false)
        defer { browser.stopBackgroundWork(); withExtendedLifetime(environment) {} }
        browser.load(files.root)
        await browser.directoryReads.task?.value
        try #require(browser.topLevelEntries.count == 2)
        try #require(browser.node(for: entries[0].url) !== browser.node(for: entries[1].url))
        try #require(browser.effectiveMode == mode)
        for chosen in entries {
            browser.select([chosen.url], scroll: false)
            try #require(browser.selectedURLs == [chosen.url])
            let target = BrowserViewController.SelectionTarget(browser: browser, urls: browser.selectedURLs)
            browser.refresh()
            await browser.directoryReads.task?.value
            #expect(browser.selectedURLs == [chosen.url])
            #expect(target.matches(browser))
            browser.select(entries.map(\.url), scroll: false)
            #expect(Set(browser.selectedURLs) == Set(entries.map(\.url)))
            #expect(!target.matches(browser))
        }
        browser.showResults(entries, total: entries.count)
        if browser.supportsMode(mode) { browser.setMode(mode, remember: false) }
        browser.select([entries[0].url], scroll: false)
        browser.showResults([entries[0].with(kind: "Changed"), entries[1]], total: entries.count)
        #expect(browser.selectedURLs == [entries[0].url])
        #expect(browser.selectedEntries.first?.kind == "Changed")
        #expect(files.snapshot() == ["untouched"])
    }

    @Test func aDeeperColumnKeepsItsSelectionAsAnotherSpellingArrives() async throws {
        let files = try TestTree("folder/untouched")
        let folder = try #require(FileEntry(url: files.url("folder")))
        let entries = Self.distinctFiles(in: folder.url)
        let reads = ControlledDirectoryBatches()
        var started = reads.started.makeAsyncIterator()
        let environment = try IndependentEnvironment(directories: reads.reader)
        let browser = BrowserViewController(services: environment.services)
        browser.view.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        browser.setMode(.columns, remember: false)
        defer { browser.stopBackgroundWork(); reads.stop(); withExtendedLifetime(environment) {} }

        browser.load(files.root)
        let root = try #require(browser.directoryReads.task)
        try #require(await started.next() == 0)
        try await reads.requests[0].send([folder], complete: true)
        reads.requests[0].finish()
        await root.value
        browser.select([folder.url], scroll: false)
        try #require(await started.next() == 1)
        let next = reads.requests[1]
        try await next.send([entries[0]])
        browser.select([entries[0].url], scroll: false)
        try #require(browser.selectedURLs == [entries[0].url])
        let table = try #require(browser.columns.focusView as? NSTableView)
        let pane = try #require(table.delegate as? ColumnPane)
        let deeperRead = try #require(pane.directoryReads.task)
        try await next.send([entries[1]])
        #expect(browser.selectedURLs == [entries[0].url])
        browser.select([entries[1].url], scroll: false)
        #expect(browser.selectedURLs == [entries[1].url])
        try await next.send([], complete: true)
        next.finish()
        await deeperRead.value
        #expect(browser.selectedURLs == [entries[1].url])
        #expect(files.snapshot() == ["folder/", "folder/untouched"])
    }

    @Test func anExpandedFolderPreservesEachExactChildOnRefresh() async throws {
        let files = try TestTree("folder/untouched")
        let folder = try #require(FileEntry(url: files.url("folder")))
        let entries = Self.distinctFiles(in: folder.url)
        let reads = ControlledDirectoryReads()
        let environment = try IndependentEnvironment(directories: reads.reader)
        let browser = BrowserViewController(services: environment.services)
        browser.view.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        browser.setMode(.list, remember: false)
        defer { browser.stopBackgroundWork(); reads.stop(); withExtendedLifetime(environment) {} }

        browser.load(files.root)
        let root = try #require(browser.directoryReads.task)
        try await reads.request(0).finish(.success([folder]))
        await root.value
        let parent = try #require(browser.node(for: folder.url))
        browser.outlineView.expandItem(parent)
        func finishChildren(_ children: [FileEntry]) async throws {
            let request = try await reads.request(for: folder.url)
            let task = browser.loading.loadChildren(of: parent, showHidden: false, applications: .standard) { _ in
                Issue.record("The existing child read was lost")
            }
            request.finish(.success(children))
            await task.value
        }
        try await finishChildren(entries)
        let first = try #require(browser.node(for: entries[0].url))
        let second = try #require(browser.node(for: entries[1].url))
        try #require(first !== second)
        browser.select([entries[0].url], scroll: false)
        try #require(browser.selectedURLs == [entries[0].url])
        browser.loadChildren(of: parent)
        try await finishChildren(entries.reversed())
        #expect(browser.node(for: entries[0].url) === first)
        #expect(browser.node(for: entries[1].url) === second)
        #expect(browser.selectedURLs == [entries[0].url])
        browser.select([entries[1].url], scroll: false)
        #expect(browser.selectedURLs == [entries[1].url])
        #expect(files.snapshot() == ["folder/", "folder/untouched"])
    }

    @Test func aRevealKeepsExactSiblingsInThePaneShowingTheirParent() async throws {
        let fixture = try NavigationFixture(reader: DirectoryReader { folder, _, _ in Self.distinctFiles(in: folder) })
        defer { fixture.close() }
        let root = fixture.tree.root.lexicallyStandardized
        let first = root.appending(path: "\u{212B}", directoryHint: .isDirectory)
        let second = root.appending(path: "\u{00C5}", directoryHint: .isDirectory)
        try #require(first != second && first.path == second.path)
        let window = fixture.delegate.openWindow(at: first, secondPane: second)
        await fixture.settle()
        let left = window.panes[0], right = window.panes[1]
        window.activate(left)
        let a = Self.distinctFiles(in: first).map(\.url)
        let b = Self.distinctFiles(in: second).map(\.url)
        let urls = [b[1], a[1], b[0], b[1]]
        let locations = try await ExternalLocation.read(urls, action: .reveal)
        #expect(locations.map(\.folder) == [second, first])
        #expect(locations.map(\.selection) == [[b[1], b[0]], [a[1]]])

        await fixture.delegate.revealInStrata(urls).value
        await fixture.settle()
        #expect(window.pane === right)
        #expect(fixture.controllers.count == 1)
        #expect(left.browser.selectedURLs == [a[1]])
        #expect(Set(right.browser.selectedURLs) == Set(b))
        #expect(left.history.back.isEmpty && right.history.back.isEmpty)
        #expect(fixture.tree.snapshot() == fixture.before)
    }

    @Test func equivalentArchiveNamesOpenOnceEach() throws {
        let files = try TestTree("untouched")
        let archives = Self.distinctFiles(in: files.root).map { $0.url.deletingPathExtension().appendingPathExtension("zip") }
        let paths = (archives + archives).map { ExternalPath(url: $0, opening: .item, opensArchive: true) }
        #expect(ExternalLocation.grouped(paths).compactMap(\.archive) == archives)
        #expect(files.snapshot() == ["untouched"])
    }

    @Test(arguments: [false, true])
    func aTrashCompletionKeepsTheSurvivingSpellingSelected(_ selectWhileMoving: Bool) async throws {
        let files = try TestTree("untouched")
        let entries = Self.distinctFiles(in: files.root) + [try #require(FileEntry(url: files.url("untouched")))]
        let reads = ControlledDirectoryReads()
        let environment = try IndependentEnvironment(directories: reads.reader)
        let browser = BrowserViewController(services: environment.services)
        browser.view.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        browser.setMode(.list, remember: false)
        defer { browser.stopBackgroundWork(); reads.stop(); withExtendedLifetime(environment) {} }
        browser.load(files.root)
        try await reads.request(0).finish(.success(entries))
        await browser.directoryReads.task?.value
        browser.applySort(.size, ascending: true, remember: false)
        try #require(browser.rowURLs == entries.map(\.url))
        let removed = entries[selectWhileMoving ? 1 : 0].url
        let survivor = entries[selectWhileMoving ? 0 : 1].url
        browser.select([removed], scroll: false)
        try #require(browser.selectedURLs == [removed])
        var requested: [URL] = []
        let command = try #require(browser.localCommands.trash(browser.selectedURLs, moving: { urls, _ in
            requested = urls
            if selectWhileMoving { browser.select([survivor], scroll: false) }
        }))
        await command.value
        #expect(requested == [removed])
        try await reads.request(1).finish(.success(entries.filter { $0.url != removed }))
        await browser.directoryReads.task?.value
        #expect(browser.selectedURLs == [survivor])
        #expect(files.snapshot() == ["untouched"])
    }
}
