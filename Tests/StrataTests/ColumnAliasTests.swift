import AppKit
import Testing
@testable import Strata
@testable import StrataFiles
@testable import StrataModel

@MainActor struct ColumnAliasTests {
    private func makeColumns(_ services: BrowserServices,
                             read: @escaping ColumnBrowserViewController.AliasFolderReader = ColumnBrowserViewController.resolveLocalAliasFolder)
        -> ColumnBrowserViewController {
        ColumnBrowserViewController(directoryReader: services.directories, preferences: services.preferences,
                                    thumbnails: services.thumbnails, itemInfo: services.itemInfo, copies: services.copies,
                                    clipboard: services.clipboard, statuses: services.statuses, names: services.folderNames,
                                    readAliasFolder: read)
    }

    private func show(_ folder: URL, in columns: ColumnBrowserViewController) async throws {
        let listing = try await DirectoryLoader.load(folder, showHidden: false, copies: columns.copies)
        columns.setRoot(listing.folder, entries: listing.entries)
    }

    private func panes(in columns: ColumnBrowserViewController) -> [ColumnPane] {
        ((columns.view as? NSScrollView)?.documentView?.subviews ?? []).compactMap { $0 as? ColumnPane }
    }

    private func listedChild(in columns: ColumnBrowserViewController) async throws -> ColumnPane {
        await columns.aliasResolution?.value
        let child = try #require(panes(in: columns).last)
        try #require(!child.isRoot)
        await child.directoryReads.task?.value
        return child
    }

    private func alias(_ alias: URL, to target: URL) throws {
        try URL.writeBookmarkData(try target.bookmarkData(options: .suitableForBookmarkFile), to: alias)
    }

    @Test func selectingAFolderAliasKeepsTheAliasSelectedAndListsTheTarget() async throws {
        let tree = try TestTree("start/", "target/nested/note.txt")
        let root = tree.url("start"), target = tree.url("target"), link = tree.url("start/shortcut")
        try alias(link, to: target)
        let env = try IndependentEnvironment()
        let columns = makeColumns(env.services)
        defer { columns.stopBackgroundWork() }
        try await show(root, in: columns)
        let first = try #require(panes(in: columns).first)
        let entry = try #require(first.entries.first)
        #expect(entry.isAlias && !entry.isFolder)

        columns.select([link])
        #expect(columns.selectedEntries.map(\.fileViewKey) == [link.fileViewKey])
        let targetPane = try await listedChild(in: columns)
        #expect(targetPane.entries.first?.name == "nested")
        #expect(columns.columnFolders.map(\.fileViewKey) == [root, target].map(\.fileViewKey))
        #expect(columns.preview == nil)
        #expect(columns.location?.fileViewKey == root.fileViewKey)
        #expect(columns.activeDirectory?.fileViewKey == root.fileViewKey)
        #expect(columns.selectedEntries.map(\.fileViewKey) == [link.fileViewKey])

        columns.moveRight(from: first)
        let nested = tree.url("target/nested")
        #expect(columns.selectedEntries.map(\.fileViewKey) == [nested.fileViewKey])
        #expect(columns.activeDirectory?.fileViewKey == target.fileViewKey)
        let nestedPane = try await listedChild(in: columns)
        #expect(nestedPane.entries.first?.name == "note.txt")
        let second = try #require(panes(in: columns).dropFirst().first)
        columns.moveLeft(from: second)
        #expect(columns.selectedEntries.map(\.fileViewKey) == [link.fileViewKey])
        #expect(columns.columnFolders.map(\.fileViewKey) == [root, target].map(\.fileViewKey))
        #expect(tree.snapshot() == ["start/", "start/shortcut", "target/", "target/nested/", "target/nested/note.txt"])
    }

    @Test(arguments: ["note.txt", "App.app", "missing", "start"])
    func anAliasThatCannotBeBrowsedKeepsItsPreview(_ name: String) async throws {
        let tree = try TestTree("start/", "note.txt", "App.app/Contents/", "missing/")
        let root = tree.url("start"), link = tree.url("start/shortcut")
        let target = tree.url(name)
        try alias(link, to: target)
        if name == "missing" { try FileManager.default.removeItem(at: target) }
        let env = try IndependentEnvironment()
        let columns = makeColumns(env.services)
        defer { columns.stopBackgroundWork() }
        try await show(root, in: columns)

        columns.select([link])
        await columns.aliasResolution?.value
        #expect(columns.preview?.entry?.fileViewKey == link.fileViewKey)
        #expect(columns.columnFolders.map(\.fileViewKey) == [root.fileViewKey])
        #expect(columns.selectedEntries.map(\.fileViewKey) == [link.fileViewKey])
        withExtendedLifetime(tree) {}
    }

    @Test func aListingRefreshKeepsAnOpenAliasColumnAndReopensAReplacedAlias() async throws {
        let tree = try TestTree("start/", "first/old.txt", "second/new.txt")
        let root = tree.url("start"), link = tree.url("start/shortcut")
        try alias(link, to: tree.url("first"))
        let env = try IndependentEnvironment()
        let columns = makeColumns(env.services)
        defer { columns.stopBackgroundWork() }
        try await show(root, in: columns)
        columns.select([link])
        let firstPane = try await listedChild(in: columns)
        #expect(firstPane.entries.first?.name == "old.txt")
        let before = try #require(panes(in: columns).last)

        try await show(root, in: columns)
        #expect(panes(in: columns).last === before)

        try FileManager.default.moveItem(at: link, to: tree.url("original"))
        try alias(link, to: tree.url("second"))
        try await show(root, in: columns)
        let newPane = try await listedChild(in: columns)
        #expect(newPane.entries.first?.name == "new.txt")
        #expect(panes(in: columns).last !== before)
        #expect(columns.selectedEntries.map(\.fileViewKey) == [link.fileViewKey])
        #expect(tree.snapshot() == ["first/", "first/old.txt", "original", "second/", "second/new.txt", "start/", "start/shortcut"])
    }

    @Test func changingOnlyTheAliasDateKeepsTheNestedSelection() async throws {
        let tree = try TestTree("start/", "target/sub/item.txt")
        let root = tree.url("start"), target = tree.url("target"), link = tree.url("start/shortcut")
        try alias(link, to: target)
        let env = try IndependentEnvironment()
        let columns = makeColumns(env.services)
        defer { columns.stopBackgroundWork() }
        try await show(root, in: columns)
        let first = try #require(panes(in: columns).first)
        let original = try #require(first.entries.first?.modified)
        columns.select([link])
        let child = try await listedChild(in: columns)
        columns.moveRight(from: first)
        let nested = try await listedChild(in: columns)
        columns.moveRight(from: child)
        let item = tree.url("target/sub/item.txt")
        try #require(columns.selectedEntries.map(\.fileViewKey) == [item.fileViewKey])

        try FileManager.default.setAttributes([.modificationDate: original.addingTimeInterval(3600)], ofItemAtPath: link.path)
        try await show(root, in: columns)
        await columns.aliasResolution?.value
        #expect(first.entries.first?.modified != original)
        #expect(panes(in: columns).last === nested)
        #expect(columns.activeDirectory?.fileViewKey == nested.folder.fileViewKey)
        #expect(columns.selectedEntries.map(\.fileViewKey) == [item.fileViewKey])
        #expect(tree.snapshot() == ["start/", "start/shortcut", "target/", "target/sub/", "target/sub/item.txt"])
    }

    @Test func refreshingAnUnchangedAliasFollowsItsRedirectedSymlink() async throws {
        let tree = try TestTree("start/", "first/old.txt", "second/new.txt", "link -> first")
        let root = tree.url("start"), shortcut = tree.url("start/shortcut")
        let link = URL(filePath: tree.url("link").path, directoryHint: .isDirectory)
        try alias(shortcut, to: link)
        let env = try IndependentEnvironment()
        let columns = makeColumns(env.services)
        defer { columns.stopBackgroundWork() }
        try await show(root, in: columns)
        let first = try #require(panes(in: columns).first)
        let original = try #require(first.entries.first)
        columns.select([shortcut])
        let old = try await listedChild(in: columns)
        try #require(old.entries.map(\.name) == ["old.txt"])
        columns.moveRight(from: first)

        try FileManager.default.removeItem(at: link)
        try tree.add(["link -> second"])
        try await show(root, in: columns)
        let current = try await listedChild(in: columns)
        #expect(first.entries.first == original)
        #expect(current.folder.fileViewKey == tree.url("second").fileViewKey)
        #expect(current.entries.map(\.name) == ["new.txt"])
        #expect(columns.activeDirectory?.fileViewKey == root.fileViewKey)
        #expect(columns.selectedEntries.map(\.fileViewKey) == [shortcut.fileViewKey])
        #expect(tree.snapshot() == ["first/", "first/old.txt", "link -> second", "second/", "second/new.txt",
                                    "start/", "start/shortcut"])
    }

    @Test func aNewerListingWinsWhileAnAliasIsResolvingAndCanReplaceAPreview() async throws {
        let tree = try TestTree("start/", "target/note.txt", "other/")
        let root = tree.url("start"), link = tree.url("start/shortcut")
        try alias(link, to: tree.url("target"))
        let env = try IndependentEnvironment()
        let reads = AliasReads()
        let columns = makeColumns(env.services, read: { entry, _, _ in await reads.read(entry) })
        defer { columns.stopBackgroundWork(); reads.stop() }
        try await show(root, in: columns)
        columns.select([link])
        await reads.waitForStart()
        try await show(root, in: columns)
        reads.finish(link, with: tree.url("other"))
        await reads.waitForStart()
        #expect(columns.columnFolders.count == 1)
        reads.finish(link, with: nil)
        await columns.aliasResolution?.value
        #expect(columns.preview?.entry?.fileViewKey == link.fileViewKey)

        try await show(root, in: columns)
        await reads.waitForStart()
        reads.finish(link, with: tree.url("target"))
        let child = try await listedChild(in: columns)
        #expect(child.entries.map(\.name) == ["note.txt"])
        #expect(columns.preview == nil)
        #expect(tree.snapshot() == ["other/", "start/", "start/shortcut", "target/", "target/note.txt"])
    }

    @Test func aLateAliasRefreshCannotReplaceANewerListingOrSelection() async throws {
        let tree = try TestTree("start/note.txt", "target/item.txt", "other/")
        let root = tree.url("start"), link = tree.url("start/shortcut"), note = tree.url("start/note.txt")
        try alias(link, to: tree.url("target"))
        let reads = AliasReads()
        let env = try IndependentEnvironment()
        let columns = makeColumns(env.services, read: { entry, _, _ in await reads.read(entry) })
        defer { columns.stopBackgroundWork(); reads.stop() }
        try await show(root, in: columns)
        columns.select([link])
        await reads.waitForStart()
        reads.finish(link, with: tree.url("target"))
        let child = try await listedChild(in: columns)

        try await show(root, in: columns)
        let refresh = try #require(columns.aliasResolution)
        await reads.waitForStart()
        try await show(root, in: columns)
        reads.finish(link, with: tree.url("other"))
        await reads.waitForStart()
        #expect(panes(in: columns).last === child)
        columns.select([note])
        reads.finish(link, with: tree.url("other"))
        await refresh.value

        #expect(refresh.isCancelled)
        #expect(columns.columnFolders.map(\.fileViewKey) == [root.fileViewKey])
        #expect(columns.selectedEntries.map(\.fileViewKey) == [note.fileViewKey])
        #expect(columns.preview?.entry?.fileViewKey == note.fileViewKey)
        #expect(tree.snapshot() == ["other/", "start/", "start/note.txt", "start/shortcut", "target/", "target/item.txt"])
    }

    @Test func rightArrowWhileAnAliasIsResolvingEntersTheTarget() async throws {
        let tree = try TestTree("start/", "target/note.txt")
        let root = tree.url("start"), target = tree.url("target"), link = tree.url("start/shortcut")
        try alias(link, to: target)
        let env = try IndependentEnvironment()
        let reads = AliasReads()
        let columns = makeColumns(env.services, read: { entry, _, _ in await reads.read(entry) })
        defer { columns.stopBackgroundWork(); reads.stop() }
        try await show(root, in: columns)
        let first = try #require(panes(in: columns).first)

        columns.select([link])
        await reads.waitForStart()
        columns.moveRight(from: first)
        #expect(columns.selectedEntries.map(\.fileViewKey) == [link.fileViewKey])
        reads.finish(link, with: target)
        _ = try await listedChild(in: columns)
        #expect(columns.activeDirectory?.fileViewKey == target.fileViewKey)
        #expect(columns.selectedEntries.map(\.fileViewKey) == [tree.url("target/note.txt").fileViewKey])
    }

    @Test func aFolderAliasInAWindowChangesTheDestinationOnlyWhenEntered() async throws {
        let tree = try TestTree("start/", "target/note.txt")
        let root = tree.url("start"), target = tree.url("target"), link = tree.url("start/shortcut")
        try alias(link, to: target)
        let reads = ControlledDirectoryReads()
        let env = try IndependentEnvironment(directories: reads.reader)
        env.preferences.viewMode = BrowserViewMode.columns.rawValue
        let owner = BrowserWindowController(location: root, services: env.services)
        defer { reads.stop(); owner.close(); owner.window?.contentViewController = nil }
        let window = try #require(owner.window)
        let browser = owner.browser
        let rootRead = browser.directoryReads.task
        let aliasEntry = try #require(FileEntry(url: link))
        try await reads.request(for: root).finish(.success([aliasEntry]))
        await rootRead?.value
        let columns = browser.columns
        let first = try #require(panes(in: columns).first)
        try #require(window.makeFirstResponder(first.tableView))

        columns.select([link])
        await columns.aliasResolution?.value
        let child = try #require(panes(in: columns).dropFirst().first)
        let childRead = try #require(child.directoryReads.task)
        #expect(child.folder.fileViewKey == target.fileViewKey)
        #expect(browser.displayedDirectory?.fileViewKey == root.fileViewKey)
        #expect(browser.targetDirectory?.fileViewKey == root.fileViewKey)
        #expect(browser.selectedURLs.map(\.fileViewKey) == [link.fileViewKey])

        columns.moveRight(from: first)
        let sidebar = owner.split.sidebar.outline
        try #require(window.makeFirstResponder(sidebar) && window.firstResponder === sidebar)
        let note = try #require(FileEntry(url: tree.url("target/note.txt")))
        try await reads.request(for: target).finish(.success([note]))
        await childRead.value
        #expect(window.firstResponder === sidebar)
        #expect(child.selectedEntries.isEmpty)
        #expect(browser.displayedDirectory?.fileViewKey == root.fileViewKey)
        #expect(browser.selectedURLs.map(\.fileViewKey) == [link.fileViewKey])

        try #require(window.makeFirstResponder(first.tableView))
        columns.moveRight(from: first)
        #expect(window.firstResponder === child.tableView)
        #expect(browser.targetDirectory?.fileViewKey == target.fileViewKey)
        #expect(browser.displayedDirectory?.fileViewKey == target.fileViewKey)
        #expect(browser.selectedURLs.map(\.fileViewKey) == [note.fileViewKey])

        columns.clearActiveSelection()
        browser.apply([aliasEntry], preservingState: true)
        await columns.aliasResolution?.value
        #expect(window.firstResponder === child.tableView)
        #expect(browser.targetDirectory?.fileViewKey == target.fileViewKey)
        #expect(browser.selectedURLs.isEmpty)

        columns.select([note.url])
        browser.apply([], preservingState: true)
        #expect(window.firstResponder === first.tableView)
        #expect(browser.targetDirectory?.fileViewKey == root.fileViewKey)
        #expect(browser.selectedURLs.isEmpty)
        #expect(tree.snapshot() == ["start/", "start/shortcut", "target/", "target/note.txt"])
    }

    nonisolated enum Replacement: CaseIterable { case row, folder, closed }

    @Test(arguments: Replacement.allCases)
    func aLateAliasResolutionCannotChangeTheNewSelectionOrReopenAColumn(_ replacement: Replacement) async throws {
        let tree = try TestTree("start/note.txt", "target/item.txt", "other/")
        let root = tree.url("start"), link = tree.url("start/shortcut"), note = tree.url("start/note.txt")
        try alias(link, to: tree.url("target"))
        let env = try IndependentEnvironment()
        let reads = AliasReads()
        let columns = makeColumns(env.services, read: { entry, _, _ in await reads.read(entry) })
        defer { columns.stopBackgroundWork(); reads.stop() }
        try await show(root, in: columns)

        columns.select([link])
        let old = try #require(columns.aliasResolution)
        await reads.waitForStart()
        columns.moveRight(from: try #require(panes(in: columns).first))
        let shown: URL
        let selection: [URL]
        switch replacement {
        case .row:
            columns.select([note])
            shown = root
            selection = [note]
        case .folder:
            shown = tree.url("other")
            try await show(shown, in: columns)
            selection = []
        case .closed:
            columns.stopBackgroundWork()
            shown = root
            selection = [link]
        }
        reads.finish(link, with: tree.url("target"))
        await old.value

        #expect(columns.columnFolders.map(\.fileViewKey) == [shown.fileViewKey])
        #expect(columns.location?.fileViewKey == shown.fileViewKey)
        #expect(columns.selectedEntries.map(\.fileViewKey) == selection.map(\.fileViewKey))
        switch replacement {
        case .row: #expect(columns.preview?.entry?.fileViewKey == note.fileViewKey)
        case .folder, .closed: #expect(columns.preview == nil)
        }
        #expect(tree.snapshot() == ["other/", "start/", "start/note.txt", "start/shortcut", "target/", "target/item.txt"])
    }

    private final class AliasReads {
        private var requests: [FilePathKey: CheckedContinuation<URL?, Never>] = [:]
        private var stopped = false
        private var started: CheckedContinuation<Void, Never>?

        func read(_ entry: FileEntry) async -> URL? {
            guard !stopped else { return nil }
            // A filesystem read can return after its caller cancels.
            return await withCheckedContinuation {
                requests[entry.fileViewKey] = $0
                started?.resume()
                started = nil
            }
        }

        func waitForStart() async {
            if requests.isEmpty { await withCheckedContinuation { started = $0 } }
        }

        func finish(_ alias: URL, with url: URL?) {
            requests.removeValue(forKey: alias.fileViewKey)?.resume(returning: url)
        }

        func stop() {
            stopped = true
            for request in requests.values { request.resume(returning: nil) }
            requests.removeAll()
        }
    }
}
