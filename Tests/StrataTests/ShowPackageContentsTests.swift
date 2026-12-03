import AppKit
import Testing
@testable import Strata
@testable import StrataFiles
@testable import StrataModel

/// Show Package Contents opens the one package selected (an app, a framework, a bundle) as a folder, in every view.
@MainActor struct ShowPackageContentsTests {
    private func settled(_ window: BrowserWindowController) async {
        for _ in 0..<50 { await window.browser.directoryReads.task?.value }
    }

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
        await settled(window)
        #expect(window.pane.location.standardizedFileURL.fileViewKey == app.standardizedFileURL.fileViewKey)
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
            await settled(window)
            #expect(window.pane.location.standardizedFileURL.fileViewKey == home.standardizedFileURL.fileViewKey)
        }
    }
}
