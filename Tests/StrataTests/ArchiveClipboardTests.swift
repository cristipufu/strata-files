import AppKit
import Testing
@testable import Strata
@testable import StrataFiles
@testable import StrataModel
@testable import StrataQueue
@testable import StrataSupport

struct ArchiveClipboardTests {
    private func cache(_ archive: URL) throws -> URL {
        let top = try #require(ArchiveCache.folder(for: archive))
        try FileManager.default.createDirectory(at: top, withIntermediateDirectories: true)
        try ArchiveCache.finish(top, from: archive)
        return top
    }

    @Test func browserCopiesTheArchivePathOfItsSelectionOrCurrentFolder() async throws {
        _ = NSApplication.shared
        let tree = try TestTree("Project/Trip.zip")
        let archive = tree.url("Project/Trip.zip")
        let top = try cache(archive)
        defer { ArchiveCache.remove(top.deletingLastPathComponent()) }
        let photos = top.appending(path: "Photos", directoryHint: .isDirectory)
        let item = photos.appending(path: "café #1.jpg", directoryHint: .notDirectory)
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
        try Data().write(to: item)
        let env = try IndependentEnvironment(), other = try IndependentEnvironment()
        defer { withExtendedLifetime((env, other)) {} }
        let browser = BrowserViewController(services: env.services)
        _ = browser.view
        defer { browser.stopBackgroundWork() }
        browser.load(photos)
        await browser.directoryReads.task?.value
        let clipboard = env.services.clipboard
        let path = archive.resolvingSymlinksInPath().lexicallyStandardized.path
        browser.select([item])
        try #require(browser.selectedEntries.count == 1)
        #expect(browser.validateMenuItem(StrataCommand.copyPath.menuItem()))
        let menu = browser.makeContextMenu()
        #expect(!menu.items.contains { $0.action == StrataCommand.copyPathForTerminal.action })
        let command = try #require(menu.items.first { $0.action == StrataCommand.copyPath.action })
        #expect(browser.validateMenuItem(command))
        browser.copyPath(nil)
        #expect(clipboard.pasteboard.string(forType: .string) == path + "/Photos/café #1.jpg")
        let revision = clipboard.pasteboard.changeCount
        browser.select([])
        #expect(!browser.validateMenuItem(command))
        browser.copyPath(command)
        #expect(clipboard.pasteboard.changeCount == revision)
        let background = browser.makeContextMenu(background: true)
        let copyFolder = try #require(background.items.first { $0.action == StrataCommand.copyPath.action })
        browser.copyPath(copyFolder)
        #expect(clipboard.pasteboard.string(forType: .string) == path + "/Photos")
        #expect(env.services.copies.clipboardPath(top) == path)
        #expect(other.services.clipboard.pasteboard.string(forType: .string) == nil)
        #expect(tree.snapshot() == ["Project/", "Project/Trip.zip"])
    }

    @Test func inspectorCopiesTheVisibleParentButRevealsTheActualSelection() async throws {
        _ = NSApplication.shared
        let tree = try TestTree("Project/Trip.zip")
        let archive = tree.url("Project/Trip.zip").resolvingSymlinksInPath().lexicallyStandardized
        let top = try cache(archive)
        defer { ArchiveCache.remove(top.deletingLastPathComponent()) }
        let photos = top.appending(path: "Photos", directoryHint: .isDirectory)
        let item = photos.appending(path: "café #1.jpg", directoryHint: .notDirectory)
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
        try Data().write(to: item)
        let env = try IndependentEnvironment()
        let inspector = InspectorViewController(services: env.services, previewScheduler: { _ in })
        _ = inspector.view
        var opened: (folder: URL, item: URL)?
        inspector.onShowFolder = { opened = ($0, $1) }
        let details = FileCollectionDetails(groups: [:], copies: env.services.copies)
        for (url, shownParent, revealed) in [(top, archive.deletingLastPathComponent(), archive),
                                              (photos, archive, photos),
                                              (item, archive.appending(path: "Photos", directoryHint: .isDirectory), item)] {
            let entry = try #require(FileEntry(url: url))
            inspector.show(entries: url == top ? [] : [entry], folder: url == top ? entry : nil,
                           folderSize: { _ in nil }, canMeasure: { _ in false })
            let row = try #require(inspector.infoRows.shown.compactMap { $0.value as? InspectorLocationView }.first)
            await row.reading?.value
            opened = nil
            try row.copyLocation()
            #expect(opened == nil)
            #expect(env.services.clipboard.pasteboard.string(forType: .string) == shownParent.path)
            #expect(details.text(for: entry) == Format.tildePath(shownParent))
            #expect(!details.toolTip(for: entry).contains(ArchiveCache.root.path))
            #expect(row.accessibilityPerformPress())
            #expect(opened?.folder.path == revealed.deletingLastPathComponent().path)
            #expect(opened?.item.path == revealed.path)
        }
        #expect(tree.snapshot() == ["Project/", "Project/Trip.zip"])
    }

    @Test func listingARestoredArchiveLearnsItsSourceBeforeDeliveringEntries() async throws {
        let tree = try TestTree("Trip.zip")
        let archive = tree.url("Trip.zip").lexicallyStandardized
        let top = try #require(ArchiveCache.folder(for: archive))
        defer { ArchiveCache.remove(top.deletingLastPathComponent()) }
        let photos = top.appending(path: "Photos", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
        let item = photos.appending(path: "one.jpg", directoryHint: .notDirectory)
        try Data().write(to: item)
        try Data(archive.path.utf8).write(to: top.deletingLastPathComponent().appending(path: "source"))
        let env = try IndependentEnvironment()
        let copies = env.services.copies
        #expect(copies.clipboardPath(item) == nil)
        #expect(!ArchiveCache.isFinished(top))
        let listing = try await DirectoryLoader.load(photos, showHidden: false, copies: copies)
        let entry = try #require(listing.entries.first)
        #expect(copies.clipboardPath(entry.url) == archive.path + "/Photos/one.jpg")
        #expect(tree.snapshot() == ["Trip.zip"])
    }

    @Test func nestedArchivesUseTheOutermostLocationAndMissingMappingsNeverLeak() throws {
        let tree = try TestTree("Trip.zip", "other.txt")
        let outer = try cache(tree.url("Trip.zip"))
        defer { ArchiveCache.remove(outer.deletingLastPathComponent()) }
        let innerArchive = outer.appending(path: "Day 1.zip", directoryHint: .notDirectory)
        try Data().write(to: innerArchive)
        let inner = try cache(innerArchive)
        defer { ArchiveCache.remove(inner.deletingLastPathComponent()) }
        let item = inner.appending(path: "Photos/one.jpg", directoryHint: .notDirectory)
        let env = try IndependentEnvironment()
        let copies = env.services.copies
        let expected = tree.url("Trip.zip").resolvingSymlinksInPath().lexicallyStandardized.path + "/Day 1.zip/Photos/one.jpg"
        #expect(copies.clipboardPath(item) == expected)
        #expect(ArchiveCache.location(of: inner)?.itemToReveal == innerArchive)
        #expect(copies.clipboardPath(inner) == tree.url("Trip.zip").lexicallyStandardized.path + "/Day 1.zip")
        let unknown = ArchiveCache.root.appending(path: UUID().uuidString + "/contents/lost.txt")
        #expect(copies.clipboardPath(unknown) == nil)
        #expect(copies.clipboardPath(ArchiveCache.root) == nil)
        let browser = BrowserViewController(services: env.services)
        let clipboard = env.services.clipboard
        clipboard.copyText("unchanged")
        let revision = clipboard.pasteboard.changeCount
        ClipboardCommands(context: browser).copyPaths([tree.url("other.txt"), unknown])
        #expect(clipboard.pasteboard.changeCount == revision)
        #expect(clipboard.pasteboard.string(forType: .string) == "unchanged")
        ClipboardCommands(context: browser).copyPaths([tree.url("other.txt"), item])
        #expect(clipboard.pasteboard.string(forType: .string) == tree.url("other.txt").path + "\n" + expected)
        #expect(tree.snapshot() == ["Trip.zip", "other.txt"])
    }

    @Test func aCycleInRestoredMetadataCannotExposeTheExtractionFolder() async throws {
        _ = NSApplication.shared
        let tree = try TestTree("Trip.zip")
        let top = try #require(ArchiveCache.folder(for: tree.url("Trip.zip")))
        defer { ArchiveCache.remove(top.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: top, withIntermediateDirectories: true)
        let item = top.appending(path: "loop.zip", directoryHint: .notDirectory)
        try Data().write(to: item)
        try Data(item.path.utf8).write(to: top.deletingLastPathComponent().appending(path: "source"))
        let env = try IndependentEnvironment()
        let copies = env.services.copies
        let listing = try await DirectoryLoader.load(top, showHidden: false, copies: copies)
        let entry = try #require(listing.entries.first)
        #expect(copies.clipboardPath(item) == nil)
        #expect(FileCollectionDetails(groups: [:], copies: copies).toolTip(for: entry) == "—\n—")
        let inspector = InspectorViewController(services: env.services, previewScheduler: { _ in })
        _ = inspector.view
        inspector.show(entries: [entry], folder: nil, folderSize: { _ in nil }, canMeasure: { _ in false })
        #expect(!inspector.infoRows.shown.contains { $0.value is InspectorLocationView })
        #expect(tree.snapshot() == ["Trip.zip"])
    }
}
