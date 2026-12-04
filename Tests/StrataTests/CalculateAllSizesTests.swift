import AppKit
import Synchronization
import Testing
@testable import Strata
@testable import StrataFiles
@testable import StrataModel

/// Calculate All Folder Sizes asks for the size of every folder listed in the folder shown, and of nothing else.
@MainActor struct CalculateAllSizesTests {
    private func window(_ browser: BrowserViewController) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 950, height: 720), styleMask: [.titled], backing: .buffered, defer: false)
        browser.view.frame = NSRect(x: 0, y: 0, width: 950, height: 720)
        window.contentViewController = browser
        window.setContentSize(browser.view.frame.size)
        return window
    }

    private nonisolated final class Reads: Sendable {
        private let paths = Mutex([String]())
        var all: [String] { paths.withLock { $0 } }
        func record(_ path: String) { paths.withLock { $0.append(path) } }
    }

    private func environment(reads: Reads, indexing: Bool = false) throws -> IndependentEnvironment {
        let preferences = try Prefs.isolated()
        preferences.indexesFiles = indexing
        return try IndependentEnvironment(preferences: preferences, folderSizes: { path, _ in
            reads.record(PathSpelling.short(URL(fileURLWithPath: path)))
            return FolderSize(bytes: 100, files: 1)
        })
    }

    private func until(_ condition: () -> Bool) async throws {
        for _ in 0..<1000 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        try #require(condition())
    }

    private func available(_ browser: BrowserViewController) -> Bool {
        browser.validateMenuItem(StrataCommand.calculateAllSizes.menuItem())
    }

    @Test(arguments: [BrowserViewMode.list, .grid, .columns, .gallery])
    func everyFolderListedIsMeasuredAndNothingElse(in mode: BrowserViewMode) async throws {
        let tree = try TestTree("home/a/data", "home/b/data", "home/ab/data", "home/regular.txt", "home/link -> a", "elsewhere/a/data")
        let before = tree.snapshot()
        let reads = Reads()
        let env = try environment(reads: reads)
        let browser = BrowserViewController(services: env.services)
        let window = window(browser)
        defer { browser.stopBackgroundWork(); window.contentViewController = nil; withExtendedLifetime(env) {} }
        browser.load(tree.url("home"))
        await browser.directoryReads.task?.value
        browser.setMode(mode, remember: false)
        browser.select([])
        try #require(available(browser))

        browser.calculateAllFolderSizes(nil)
        let expected = ["a", "ab", "b"].map { PathSpelling.short(tree.url("home/\($0)")) }
        try await until { Set(reads.all) == Set(expected) }
        try await until { expected.allSatisfy { FolderSizer.cached(URL(fileURLWithPath: $0), asked: true) != nil } }
        #expect(reads.all.sorted() == expected.sorted())
        #expect(!available(browser))
        browser.calculateAllFolderSizes(nil)
        #expect(reads.all.count == 3)
        #expect(tree.snapshot() == before)
    }

    @Test func aSelectionDoesNotNarrowItAndTheSelectionIsKept() async throws {
        let tree = try TestTree("home/a/data", "home/b/data", "home/c.txt")
        let reads = Reads()
        let env = try environment(reads: reads)
        let browser = BrowserViewController(services: env.services)
        let window = window(browser)
        defer { browser.stopBackgroundWork(); window.contentViewController = nil; withExtendedLifetime(env) {} }
        browser.load(tree.url("home"))
        await browser.directoryReads.task?.value
        browser.select([tree.url("home/c.txt")])
        browser.calculateAllFolderSizes(nil)
        try await until { reads.all.count == 2 }
        #expect(browser.selectedURLs == [tree.url("home/c.txt")])
    }

    @Test func inColumnsItMeasuresTheFocusedColumnsFoldersNotTheRoots() async throws {
        let tree = try TestTree("home/nested/x/data", "home/nested/y/data", "home/nested/file.txt", "home/other/data")
        let reads = Reads()
        let env = try environment(reads: reads)
        let browser = BrowserViewController(services: env.services)
        let window = window(browser)
        defer { browser.stopBackgroundWork(); window.contentViewController = nil; withExtendedLifetime(env) {} }
        browser.load(tree.url("home"))
        await browser.directoryReads.task?.value
        browser.setMode(.columns)
        browser.select([tree.url("home/nested")])
        let scroll = try #require(browser.columns.view as? NSScrollView)
        let child = try #require(scroll.documentView?.subviews.compactMap { $0 as? ColumnPane }
            .first { $0.folder.fileViewKey == tree.url("home/nested").fileViewKey })
        await child.directoryReads.task?.value
        browser.select([tree.url("home/nested/file.txt")])
        try #require(browser.columns.activeDirectory?.fileViewKey == tree.url("home/nested").fileViewKey)

        browser.calculateAllFolderSizes(nil)
        try await until { reads.all.count == 2 }
        #expect(reads.all.sorted() == ["x", "y"].map { PathSpelling.short(tree.url("home/nested/\($0)")) })
    }

    @Test func itIsOffWhenThereIsNothingToAskForOrNoWalkMayStart() async throws {
        let tree = try TestTree("flat/file.txt", "link-target/data", "withLink/link -> ../link-target", "results/a/data")
        let reads = Reads()
        let env = try environment(reads: reads)
        let browser = BrowserViewController(services: env.services)
        let window = window(browser)
        defer { browser.stopBackgroundWork(); window.contentViewController = nil; withExtendedLifetime(env) {} }
        browser.load(tree.url("flat"))
        await browser.directoryReads.task?.value
        #expect(!available(browser))
        browser.load(tree.url("withLink"))
        await browser.directoryReads.task?.value
        #expect(!available(browser))
        browser.calculateAllFolderSizes(nil)
        #expect(reads.all.isEmpty)

        browser.load(tree.url("results"))
        await browser.directoryReads.task?.value
        try #require(available(browser))
        #expect(reads.all.isEmpty)
        browser.setMode(.treemap, remember: false)
        #expect(!available(browser))
        browser.setMode(.list, remember: false)
        browser.showResults([], total: 0)
        #expect(!available(browser))
    }

    @Test func withTheIndexOnSizesComeWithItAndThereIsNothingToAskFor() async throws {
        let tree = try TestTree("Apps/", "home/a/data", "home/b/data")
        let reads = Reads()
        let preferences = try Prefs.isolated()
        preferences.indexesFiles = true
        let env = try IndependentEnvironment(preferences: preferences, folderSizes: { path, _ in
            reads.record(path)
            return FolderSize(bytes: 100, files: 1)
        }, indexedFolders: (home: tree.url("home"), applications: tree.url("Apps")))
        let browser = BrowserViewController(services: env.services)
        let window = window(browser)
        defer { browser.stopBackgroundWork(); window.contentViewController = nil; withExtendedLifetime(env) {} }
        try #require(env.services.index.isOn)
        browser.load(tree.url("home"))
        await browser.directoryReads.task?.value
        #expect(!available(browser))
        let before = reads.all
        browser.calculateAllFolderSizes(nil)
        #expect(!browser.sizer.hasPending || reads.all == before)
        #expect(!browser.sizer.isAskedFor(tree.url("home/a")) && !browser.sizer.isAskedFor(tree.url("home/b")))
    }

    @Test func theMenuTheShortcutAndThePaletteShareOneCommandThatIsOffWhileTheFolderLoads() async throws {
        let command = StrataCommand.calculateAllSizes
        #expect(command.key == "i" && command.modifiers == [.command, .option])
        let tree = try TestTree("home/a/data")
        let env = try environment(reads: Reads())
        let browser = BrowserViewController(services: env.services)
        let window = window(browser)
        defer { browser.stopBackgroundWork(); window.contentViewController = nil; withExtendedLifetime(env) {} }
        browser.load(tree.url("home"))
        #expect(!available(browser))
        await browser.directoryReads.task?.value
        #expect(available(browser))
    }
}
