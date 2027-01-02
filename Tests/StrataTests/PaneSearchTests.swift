import AppKit
import Testing
import os
@testable import StrataIndex
@testable import Strata
@testable import StrataSearch

/// A pane's searches: a folder the index doesn't cover is read directly, the pane keeps its search's line, and a search
/// still running when the pane goes elsewhere never shows its results there (late results never win).
@MainActor struct PaneSearchTests {
    private func shown(_ pane: Pane) -> Set<String> { Set(pane.browser.topLevelEntries.map(\.name)) }

    private func indexedServices(in environment: IndependentEnvironment, using fixture: IndexWorkerFixture,
                                 contentRoots: [URL]) -> BrowserServices {
        let owner = environment.services
        let index = FileIndex(storage: environment.storage, copies: owner.copies, preferences: owner.preferences, store: fixture.store)
        return BrowserServices.configured(transfers: owner.transfers, visits: owner.visits, windows: .headless,
            remote: owner.remote, containers: owner.containers, containerStore: owner.containerStore,
            clipboard: owner.clipboard, index: index, contentRoots: contentRoots)
    }

    @Test func aBuildCanMoveItsProjectAcrossASizeFilterWithoutChangingSearchableNames() async throws {
        let tree = try TestTree(".state/", "work/Project/.build/product", "other/")
        let fixture = try await IndexWorkerFixture.start(tree)
        let environment = try IndependentEnvironment()
        defer { withExtendedLifetime(environment) {} }
        let services = indexedServices(in: environment, using: fixture, contentRoots: [])
        let work = tree.url("work")
        let pane = Pane(location: work, services: services)
        let query = "kind:folder size:>1kb"
        let initial = await services.index.understand(query, in: work)
        try #require(initial?.total == 0)
        let changes = OSAllocatedUnfairLock(initialState: IndexChanges())
        fixture.worker.onChange = { event in changes.withLock { $0.formUnion(event) } }
        try Data(repeating: 1, count: 2048).write(to: tree.url("work/Project/.build/product"))
        fixture.worker.receive([.change(tree.url("work/Project/.build").path, id: fixture.eventID + 10)])
        await fixture.checkpoint()
        fixture.clock.withLock { $0 += 31_000_000_000 }
        await fixture.checkpoint()
        let build = changes.withLock { $0 }
        try #require(build.affectsCapacity && !build.affectsSearch)
        let updated = await services.index.understand(query, in: work)
        #expect(updated?.hits.map(\.path) == [tree.url("work/Project").path])

        for text in [query, "folders bigger than 1kb", "size:<1kb"] {
            pane.navigate(to: .search(text, scope: work))
            #expect(pane.search.affects(build))
            var rename = IndexChanges()
            rename.insert(tree.url("work/Project/.build/product").path, hiddenOrNoise: true, affectsCapacity: false)
            #expect(!pane.search.affects(rename))
            pane.navigate(to: .search(text, scope: tree.url("other")))
            #expect(!pane.search.affects(build))
            pane.navigate(to: .search(text, scope: nil))
            #expect(pane.search.affects(build))
        }
        pane.navigate(to: .search("Project", scope: work))
        #expect(!pane.search.affects(build))
        pane.navigate(to: .recents)
        #expect(!pane.search.affects(build))
        #expect(TestTree.listing(of: work) == ["Project/", "Project/.build/", "Project/.build/product"])
    }

    enum AfterNames { case select, navigate, replaceOwner }

    @Test(arguments: [AfterNames.select, .navigate, .replaceOwner])
    func namesArriveBeforeContentAndTheCallbackKeepsControl(_ action: AfterNames) async throws {
        let tree = try TestTree(".state/", "docs/quartz.txt", "docs/note.txt", "elsewhere/next.txt")
        let note = tree.url("docs/note.txt")
        try Data("The quartz crystal was identified as quartz.".utf8).write(to: note)
        let fixture = try await IndexWorkerFixture.start(tree)
        let environment = try IndependentEnvironment()
        defer { withExtendedLifetime(environment) {} }
        let services = indexedServices(in: environment, using: fixture, contentRoots: [tree.url("docs")])
        try #require(await services.index.covers(tree.url("docs")))
        try #require(services.contentIndex.scope.searches(in: tree.url("docs")))
        await services.contentIndex.refreshAndSave([note])
        try #require(await services.contentIndex.indexedFileCount == 1)
        let controller = BrowserWindowController(location: tree.url("docs"), services: services)
        defer { controller.close() }
        let pane = controller.pane
        await pane.browser.directoryReads.task?.value
        var first: Set<String>?
        weak let original = pane.search
        pane.search.onSummary = { _ in
            pane.search.onSummary = nil
            first = shown(pane)
            switch action {
            case .select: pane.browser.select([tree.url("docs/quartz.txt")])
            case .navigate: controller.go(.folder(tree.url("elsewhere")), in: pane)
            case .replaceOwner: pane.search = PaneSearch(pane: pane, services: services)
            }
        }
        defer { pane.search.onSummary = nil }
        controller.search("quartz", in: tree.url("docs"))
        let running = pane.search.task
        await running?.value
        #expect(first == ["quartz.txt"])
        switch action {
        case .replaceOwner:
            #expect(original == nil)
            #expect(shown(pane) == ["quartz.txt"])
            #expect(await services.contentIndex.vectorStorageBytes.word == 0)
        case .navigate:
            await pane.browser.directoryReads.task?.value
            #expect(!pane.browser.isShowingResults && shown(pane) == ["next.txt"])
            #expect(await services.contentIndex.vectorStorageBytes.word == 0)
        case .select:
            #expect(shown(pane) == ["quartz.txt", "note.txt"])
            #expect(pane.browser.selectedURLs.map(\.lastPathComponent) == ["quartz.txt"])
            pane.browser.select([note])
            pane.search.refreshAfterFileChanges()
            await pane.search.task?.value
            #expect(pane.browser.selectedURLs.map(\.lastPathComponent) == ["note.txt"])
        }
    }

    @Test func aFileChangeReadsPastTheFinishedFolderScanAndPreservesSelection() async throws {
        let tree = try TestTree("report.txt", "sibling.txt")
        let environment = try IndependentEnvironment()
        let controller = BrowserWindowController(location: tree.root, services: environment.services)
        defer { controller.close() }
        let pane = controller.pane
        await pane.browser.directoryReads.task?.value
        controller.search("report", in: tree.root)
        await pane.search.task?.value
        try #require(shown(pane) == ["report.txt"])
        pane.browser.select([tree.url("report.txt")])
        try tree.add(["report-2.txt"])
        pane.browser.refreshResults()
        await pane.search.task?.value
        #expect(shown(pane) == ["report.txt", "report-2.txt"])
        #expect(pane.browser.selectedURLs.map(\.lastPathComponent) == ["report.txt"])
        #expect(tree.snapshot() == ["report-2.txt", "report.txt", "sibling.txt"])
    }

    @Test func aFolderTheIndexDoesntCoverIsSearchedDirectly() async throws {
        let tree = try TestTree("docs/report-2024.txt", "docs/notes.txt", "docs/inner/report-old.txt")
        let environment = try IndependentEnvironment()
        let controller = BrowserWindowController(location: tree.url("docs"), services: environment.services)
        let pane = controller.pane
        controller.search("report", in: tree.url("docs"))
        for _ in 0..<500 where !pane.search.summary.contains("searched directly") { try await Task.sleep(for: .milliseconds(10)) }
        #expect(pane.search.summary.hasPrefix("2 results"))
        #expect(shown(pane) == ["report-2024.txt", "report-old.txt"])
        #expect(tree.snapshot() == ["docs/", "docs/inner/", "docs/inner/report-old.txt", "docs/notes.txt", "docs/report-2024.txt"])
    }

    @Test func aSearchStillRunningWhenThePaneGoesBackToItsFolderNeverShows() async throws {
        let tree = try TestTree("docs/report.txt", "docs/notes.txt")
        let environment = try IndependentEnvironment()
        let controller = BrowserWindowController(location: tree.url("docs"), services: environment.services)
        let pane = controller.pane
        await pane.browser.directoryReads.task?.value
        controller.search("report", in: tree.url("docs"))
        let running = try #require(pane.search.task)
        controller.go(.folder(tree.url("docs")), in: pane)
        #expect(pane.search.task == nil)
        await running.value
        await pane.browser.directoryReads.task?.value
        #expect(!pane.browser.isShowingResults && shown(pane) == ["notes.txt", "report.txt"])
        #expect(tree.snapshot() == ["docs/", "docs/notes.txt", "docs/report.txt"])
    }

    @Test func aFolderScanStillReadingWhenThePaneGoesBackToItsFolderNeverShows() async throws {
        let tree = try TestTree("docs/report.txt", "docs/notes.txt")
        let environment = try IndependentEnvironment()
        let controller = BrowserWindowController(location: tree.url("docs"), services: environment.services)
        let pane = controller.pane
        await pane.browser.directoryReads.task?.value
        // The scan waits on a queue held here, so the pane leaves while it's still reading. Nothing between holding and
        // letting go throws: a queue released while held would end the test process.
        let scans = DispatchQueue(label: "Held folder scan")
        scans.suspend()
        pane.search = PaneSearch(pane: pane, services: environment.services, scans: scans)
        // Its first line comes from the scan's loop, while the scan waits.
        await withCheckedContinuation { reading in
            pane.search.onSummary = { _ in
                pane.search.onSummary = nil
                reading.resume()
            }
            controller.search("report", in: tree.url("docs"))
        }
        let running = pane.search.task
        controller.go(.folder(tree.url("docs")), in: pane)
        await pane.browser.directoryReads.task?.value
        scans.resume()
        await running?.value
        #expect(running != nil)
        #expect(!pane.browser.isShowingResults && shown(pane) == ["notes.txt", "report.txt"])
        #expect(tree.snapshot() == ["docs/", "docs/notes.txt", "docs/report.txt"])
    }

    @Test func aSearchTheIndexIsntReadyForNeverShowsOverTheFolderThePaneWentTo() async throws {
        let tree = try TestTree("docs/notes.txt")
        let environment = try IndependentEnvironment()
        let controller = BrowserWindowController(location: tree.url("docs"), services: environment.services)
        let pane = controller.pane
        await pane.browser.directoryReads.task?.value
        try #require(!environment.services.index.isReady)
        for destination in [Destination.search("notes", scope: nil), .recents] {
            controller.go(destination, in: pane)
            let running = try #require(pane.search.task)
            controller.go(.folder(tree.url("docs")), in: pane)
            await running.value
            await pane.browser.directoryReads.task?.value
            #expect(!pane.browser.isShowingResults && shown(pane) == ["notes.txt"], "\(destination)")
        }
        #expect(tree.snapshot() == ["docs/", "docs/notes.txt"])
    }
}
