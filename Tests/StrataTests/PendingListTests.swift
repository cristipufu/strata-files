import AppKit
import Testing
@testable import Strata
@testable import StrataFiles
@testable import StrataModel

@MainActor struct PendingListTests {
    @Test func reloadingBeforeTheFirstReadCannotReorderThePreviousFoldersFilteredRows() async throws {
        let files = try TestTree("first/alpha", "first/bravo", "first/charlie", "next/chosen", "next/other")
        let before = files.snapshot()
        let reads = ControlledDirectoryReads()
        let environment = try IndependentEnvironment(directories: reads.reader)
        let browser = BrowserViewController(services: environment.services)
        let target = files.url("next")
        let order = FolderPresentation(mode: .list, sort: .init(key: .size, ascending: true), iconSize: 64)
        environment.services.folderViews.save(order, for: target)
        browser.view.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        browser.setMode(.list, remember: false)
        defer { browser.stopBackgroundWork(); reads.stop(); withExtendedLifetime(environment) {} }

        browser.load(files.url("first"))
        let initial = try #require(browser.directoryReads.task)
        let first = ["alpha", "bravo", "charlie"].enumerated().map { index, name in
            entry(files.url("first/" + name), size: Int64(3 - index))
        }
        try await reads.request(0).finish(.success(first))
        await initial.value
        browser.setFilter("bravo")
        let outline = browser.outlineView
        try #require(outline.numberOfRows == 1)
        let displayed = try #require(outline.item(atRow: 0) as? FileNode)
        let chosen = entry(files.url("next/chosen"), size: 2), other = entry(files.url("next/other"), size: 1)
        browser.load(target, selection: [chosen.url])
        browser.reloadFolder(nil)
        let reload = try #require(browser.directoryReads.task)
        try #require(browser.isLoadingFolder && browser.filtering.typed.isEmpty)
        // Do not send a native move if the outline still has fewer rows than its data source advertises.
        try #require(browser.visibleRows.count == outline.numberOfRows)
        #expect(browser.visibleRows.first === displayed)
        browser.indexChanged()
        try #require(!browser.resorting.isScheduled)

        // Superseding a read must not cancel the loading state for the visit.
        let deadline = ContinuousClock.now + .seconds(15)
        while outline.numberOfRows > 0 {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(browser.visibleRows.isEmpty)
        #expect(browser.isLoadingFolder)
        try await reads.request(for: target).finish(.success([chosen, other]))
        await reload.value
        #expect(browser.visibleRows.map(\.entry) == [other, chosen])
        #expect(browser.selectedURLs == [chosen.url])
        #expect(outline.numberOfRows == 2)
        #expect(files.snapshot() == before)
    }

    private func entry(_ url: URL, size: Int64) -> FileEntry {
        FileEntry(url: url, name: url.lastPathComponent, isDirectory: false, isPackage: false, isHidden: false,
                  isSymlink: false, isVolume: false, size: size, modified: nil, created: nil, added: nil,
                  kind: "Document", contentType: nil)
    }
}
