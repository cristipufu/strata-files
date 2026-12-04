import AppKit
import Testing
@testable import Strata
@testable import StrataFiles
@testable import StrataModel

/// Show Package Contents opens the one package selected (an app, a framework, a bundle) as a folder, in every view.
@MainActor struct ShowPackageContentsTests {
    @Test(arguments: [BrowserViewMode.list, .grid, .columns, .gallery])
    func theSelectedPackageIsOpenedAsAFolderAndNothingChanges(in mode: BrowserViewMode) async throws {
        let tree = try TestTree("home/Tool.app/Contents/Info.plist", "home/Other.app/Contents/Info.plist", "home/notes.txt", "home/Tool.apps/")
        let before = tree.snapshot()
        let env = try IndependentEnvironment()
        let window = BrowserWindowController(location: tree.url("home"), services: env.services)
        defer { window.close(); withExtendedLifetime(env) {} }
        let browser = window.browser
        await browser.directoryReads.task?.value
        browser.setMode(mode, remember: false)
        let app = tree.url("home/Tool.app")
        browser.select([app])
        try #require(browser.selectedEntries.first?.isPackage == true)
        #expect(browser.validateMenuItem(StrataCommand.showPackageContents.menuItem()))

        browser.showPackageContents(nil)
        await browser.directoryReads.task?.value
        #expect(window.pane.location.standardizedFileURL.fileViewKey == app.standardizedFileURL.fileViewKey)
        #expect(browser.nodes.map(\.entry.name) == ["Contents"])
        #expect(tree.snapshot() == before)
    }

    @Test func nothingHappensWithoutExactlyOnePackageSelected() async throws {
        let tree = try TestTree("home/Tool.app/Contents/Info.plist", "home/Other.app/Contents/Info.plist", "home/notes.txt")
        let env = try IndependentEnvironment()
        let window = BrowserWindowController(location: tree.url("home"), services: env.services)
        defer { window.close(); withExtendedLifetime(env) {} }
        let browser = window.browser
        await browser.directoryReads.task?.value
        let home = tree.url("home")
        for selection in [[], [tree.url("home/notes.txt")], [tree.url("home/Tool.app"), tree.url("home/Other.app")]] {
            browser.select(selection)
            #expect(!browser.validateMenuItem(StrataCommand.showPackageContents.menuItem()))
            browser.showPackageContents(nil)
            await browser.directoryReads.task?.value
            #expect(window.pane.location.standardizedFileURL.fileViewKey == home.standardizedFileURL.fileViewKey)
        }
    }
    @Test func contentsCommandsKeepTheirSelectionViewAndPane() async throws {
        let tree = try TestTree("Tool.app/Contents/", "Other.app/Contents/", "one.zip", "two.zip")
        let env = try IndependentEnvironment()
        let window = BrowserWindowController(location: tree.root, services: env.services)
        defer { window.close(); withExtendedLifetime(env) {} }
        let browser = window.browser
        await browser.directoryReads.task?.value
        let home = window.pane.location
        for (command, first, second) in [(StrataCommand.showPackageContents, "Tool.app", "Other.app"),
                                         (.openArchiveAsFolder, "one.zip", "two.zip")] {
            browser.select([tree.url(first)])
            let item = try #require(browser.makeContextMenu().items.first { $0.action == command.action })
            try #require(browser.validateMenuItem(item))
            browser.select([tree.url(second)])
            #expect(!browser.validateMenuItem(item))
            NSApp.sendAction(command.action, to: browser, from: item)
            #expect(browser.fetches.action == nil)
            #expect(window.pane.location == home)
            browser.fetches.cancelAction()
        }

        browser.select([tree.url("Tool.app")])
        let package = try #require(window.paletteCommand(.showPackageContents))
        browser.setMode(.grid, remember: false)
        browser.select([tree.url("Tool.app")])
        try #require(browser.selectedEntries.first?.isPackage == true)
        package.run()
        #expect(window.pane.location == home)
        let current = try #require(window.paletteCommand(.showPackageContents))
        current.run()
        await browser.directoryReads.task?.value
        #expect(window.pane.location.lexicallyStandardized.fileViewKey == tree.url("Tool.app").lexicallyStandardized.fileViewKey)
    }

    @Test func explicitArchiveBrowsingPreservesTheDoubleClickChoice() async throws {
        let tree = try TestTree("file.zip", "app.jar")
        let env = try IndependentEnvironment()
        let browser = BrowserViewController(services: env.services)
        _ = browser.view
        browser.load(tree.root)
        await browser.directoryReads.task?.value
        defer { browser.stopBackgroundWork(); withExtendedLifetime(env) {} }
        for preference in [false, true] {
            env.preferences.openArchivesAsFolders = preference
            for name in ["file.zip", "app.jar"] {
                browser.select([tree.url(name)])
                let entry = try #require(browser.selectedEntries.first)
                let command = StrataCommand.openArchiveAsFolder
                let item = try #require(browser.makeContextMenu().items.first { $0.action == command.action })
                #expect(browser.validateMenuItem(item))
                #expect(browser.opensAsFolder(entry) == (preference && name == "file.zip"))
            }
        }
    }

    @Test func archivesRequireARegularFileAtTheTimeOfTheCacheLookup() throws {
        let tree = try TestTree("dir.zip/", "file.zip", "link.zip -> file.zip", "broken.zip -> missing")
        let pipe = tree.url("pipe.zip")
        try #require(mkfifo(pipe.path, 0o600) == 0)
        #expect(ArchiveCache.lookup(pipe) == nil)
        #expect(ArchiveCache.lookup(tree.url("dir.zip")) == nil)
        #expect(ArchiveCache.lookup(tree.url("broken.zip")) == nil)
        let file = try #require(ArchiveCache.folder(for: tree.url("file.zip")))
        #expect(ArchiveCache.folder(for: tree.url("link.zip")) == file)
    }

}
