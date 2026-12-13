import AppKit
import Testing
@testable import Strata
@testable import StrataFiles
@testable import StrataModel

@MainActor struct ResultsPreferenceTests {
    @Test(arguments: [false, true])
    func aDensityChangeKeepsTheSelectedFileInTheCurrentOrder(_ changeFoldersFirst: Bool) throws {
        let files = try TestTree("a.txt", "b/")
        let file = try #require(FileEntry(url: files.url("a.txt")))
        let folder = try #require(FileEntry(url: files.url("b")))
        let environment = try IndependentEnvironment()
        environment.preferences.foldersFirst = true
        let browser = BrowserViewController(services: environment.services)
        browser.view.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        browser.setMode(.list, remember: false)
        defer { browser.stopBackgroundWork(); withExtendedLifetime(environment) {} }
        browser.showResults([file, folder], total: 2)
        browser.applySort(.name, ascending: true)
        browser.select([file.url], scroll: false)
        let outline = browser.outlineView
        func displayed() -> [URL] {
            (0..<outline.numberOfRows).compactMap { (outline.item(atRow: $0) as? FileNode)?.url }
        }
        try #require(displayed() == [folder.url, file.url])
        try #require(browser.selectedURLs == [file.url])
        let order = changeFoldersFirst ? [file.url, folder.url] : [folder.url, file.url]
        if changeFoldersFirst { environment.preferences.foldersFirst = false }
        #expect(browser.visibleRows.map(\.url) == order)
        #expect(displayed() == order)
        #expect(browser.selectedURLs == [file.url])

        environment.preferences.density = environment.preferences.density == 2 ? 0 : 2
        #expect(displayed() == order)
        #expect(browser.selectedURLs == [file.url])
        #expect(files.snapshot() == ["a.txt", "b/"])
    }
}
