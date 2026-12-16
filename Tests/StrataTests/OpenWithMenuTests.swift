import AppKit
import Testing
@testable import Strata
@testable import StrataFiles

/// Open With is filled the first time it opens, away from the main thread, not on every right-click.
@MainActor struct OpenWithMenuTests {
    @Test func openWithFillsItselfWhenItFirstOpens() async throws {
        _ = NSApplication.shared  // AppKit dispatches a menu item through the application.
        var chosen: [URL] = []
        var loads = 0
        let textEdit = URL(fileURLWithPath: "/System/Applications/TextEdit.app")
        let menu = OpenWithMenu(load: {
            loads += 1
            var app = OpenWithApp(textEdit)
            app.isDefault = true
            return [app]
        }, open: { chosen.append($0) })
        let item = menu.item
        #expect(item.representedObject as? OpenWithMenu === menu)
        #expect(menu.items.map(\.title) == [String(localized: "Loading…")] && loads == 0)
        let submenu = try #require(item.submenu)
        menu.menuNeedsUpdate(submenu)
        menu.menuNeedsUpdate(submenu)
        await menu.loading?.value
        #expect(loads == 1)
        let name = FileManager.default.displayName(atPath: textEdit.path)
        #expect(menu.items.map(\.title) == [String(localized: "\(name) (default)",
                                                   comment: "Open With submenu: the app that opens the file by default")])
        let offered = try #require(menu.items.first)
        #expect(offered.image != nil)
        if offered.responds(to: NSSelectorFromString("preferredImageVisibility")) {
            #expect((offered.value(forKey: "preferredImageVisibility") as? NSNumber)?.intValue == 1)
        }
        submenu.performActionForItem(at: 0)
        #expect(chosen == [textEdit])
        menu.menuNeedsUpdate(submenu)
        #expect(menu.loading == nil && loads == 1)
    }

    @Test func openWithSaysSoWhenNoAppOpensIt() async throws {
        let menu = OpenWithMenu(load: { [] }, open: { _ in Issue.record("An empty menu cannot open an app") })
        menu.menuNeedsUpdate(try #require(menu.item.submenu))
        await menu.loading?.value
        #expect(menu.items.map(\.title) == [String(localized: "No App", comment: "Inspector Open With menu: no app can open the item")])
    }

    @Test func onlyCommonApplicationsAppearAndTheLimitAppliesAfterMatching() async {
        let first = URL(filePath: "/sample.txt"), second = URL(filePath: "/folder", directoryHint: .isDirectory)
        let editor = URL(filePath: "/System/Applications/TextEdit.app", directoryHint: .isDirectory)
        let other = URL(filePath: "/System/Applications/Preview.app", directoryHint: .isDirectory)
        let handlers: @Sendable (URL) -> [URL] = { $0 == first ? [other, editor] : [editor] }
        let mixed = await OpenWithApp.all(opening: [first, second], limit: 1, applications: handlers,
                                          defaultApplication: { $0 == first ? other : editor })
        #expect(mixed.map(\.url) == [editor])
        #expect(mixed.map(\.isDefault) == [false])
        let same = await OpenWithApp.all(opening: [second, first], limit: 1, applications: handlers, defaultApplication: { _ in editor })
        #expect(same.map(\.url) == [editor])
        #expect(same.map(\.isDefault) == [true])
        let none = await OpenWithApp.all(opening: [first, second], limit: 1,
                                         applications: { $0 == first ? [other] : [editor] }, defaultApplication: { _ in nil })
        #expect(none.isEmpty)
    }

    @Test func aClosedLookupCannotReplaceTheNextMenuAndReleasingTheMenuCancelsItsLookup() async throws {
        let (started, didStart) = AsyncStream<Void>.makeStream()
        var starts = started.makeAsyncIterator()
        var completions: [CheckedContinuation<[OpenWithApp], Never>] = []
        defer { completions.forEach { $0.resume(returning: []) } }
        var owner: OpenWithMenu? = OpenWithMenu(load: {
            await withCheckedContinuation { completions.append($0); didStart.yield(()) }
        }, open: { _ in Issue.record("No app was selected") })
        let released = { [weak owner] in owner == nil }
        let submenu = try #require(owner?.item.submenu)
        owner?.menuNeedsUpdate(submenu)
        let first = try #require(owner?.loading)
        _ = await starts.next()
        owner?.menuDidClose(submenu)
        #expect(first.isCancelled)
        owner?.menuNeedsUpdate(submenu)
        let second = try #require(owner?.loading)
        _ = await starts.next()
        completions.removeFirst().resume(returning: [])
        await first.value
        #expect(owner?.loading == second)
        #expect(submenu.items.map(\.title) == [String(localized: "Loading…")])
        owner = nil
        #expect(released() && second.isCancelled)
        completions.removeFirst().resume(returning: [])
        await second.value
        #expect(submenu.items.map(\.title) == [String(localized: "Loading…")])
    }

    @Test func everySelectedDirectoryMustBeLocalInEitherOrder() async throws {
        let env = try IndependentEnvironment()
        let tree = try TestTree("project/", "file.txt")
        let window = BrowserWindowController(location: tree.root, services: env.services)
        defer { window.close() }
        let pane = window.browser
        await pane.directoryReads.task?.value
        let localFolder = try #require(FileEntry(url: tree.url("project")))
        let localFile = try #require(FileEntry(url: tree.url("file.txt")))
        func offers(_ entries: [FileEntry]) throws -> Bool {
            pane.showResults([], total: 0)  // A refresh of the same files preserves their previous order.
            pane.showResults(entries, total: entries.count)
            pane.select(entries.map(\.url))
            try #require(pane.selectedURLs == entries.map(\.url))
            return pane.makeContextMenu().items.contains { $0.representedObject is OpenWithMenu }
        }
        #expect(try offers([localFolder]))
        #expect(try offers([localFile, localFolder]))
        for root in [env.services.copies.remoteCopies.root, env.services.copies.containerCopies.root, ArchiveCache.root] {
            let file = FileEntry(url: root.appending(path: "remote.txt"), values: URLResourceValues())
            #expect(try offers([file]))
            #expect(try offers([localFolder, file]))
            for isPackage in [false, true] {
                let name = isPackage ? "Tool.app" : "folder"
                let folder = FileEntry(url: root.appending(path: name, directoryHint: .isDirectory),
                                       name: name, isDirectory: true, isPackage: isPackage, isHidden: false, isSymlink: false,
                                       isVolume: false, size: nil, modified: nil, created: nil, added: nil, kind: "", contentType: nil)
                #expect(try !offers([folder]))
                #expect(try !offers([localFile, folder]))
                #expect(try !offers([folder, localFile]))
            }
        }
    }

    @Test func nativeMenuOpensItsCapturedFolderAndCannotRedirectAfterASelectionOrNavigationChange() async throws {
        let env = try IndependentEnvironment()
        let tree = try TestTree("project/", "other/")
        let window = BrowserWindowController(location: tree.root, services: env.services)
        defer { window.close() }
        let pane = window.browser
        await pane.directoryReads.task?.value
        pane.select([tree.url("project")])
        let chosen = pane.selectedURLs
        try #require(chosen.count == 1)
        let app = OpenWithApp(URL(filePath: "/System/Applications/TextEdit.app", directoryHint: .isDirectory))
        var lookups: [[URL]] = [], launches: [[URL]] = []
        let applications = FileApplications(candidates: { urls in lookups.append(urls); return [app] }, launch: { urls, target, _ in
            #expect(target == app.url)
            launches.append(urls)
        })
        let menu = pane.makeContextMenu(applications: applications)
        let item = try #require(menu.items.first { $0.representedObject is OpenWithMenu })
        let submenu = try #require(item.submenu)
        let owner = try #require(item.representedObject as? OpenWithMenu)
        owner.menuNeedsUpdate(submenu)
        await owner.loading?.value
        #expect(lookups == [chosen])
        submenu.performActionForItem(at: 0)
        #expect(launches == [chosen])
        pane.select([tree.url("other")])
        submenu.performActionForItem(at: 0)
        #expect(launches == [chosen])
        pane.load(tree.url("other"))
        await pane.directoryReads.task?.value
        pane.load(tree.root)
        await pane.directoryReads.task?.value
        pane.select(chosen)
        try #require(pane.selectedURLs == chosen)
        submenu.performActionForItem(at: 0)
        #expect(launches == [chosen])
    }
}
