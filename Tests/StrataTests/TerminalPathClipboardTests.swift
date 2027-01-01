import AppKit
import Testing
@testable import Strata

struct TerminalPathClipboardTests {
    @Test func contextMenuCopiesShellArgumentsForSelectedLocalItems() async throws {
        _ = NSApplication.shared
        let tree = try TestTree("Project Files/", "Sam's $(draft) [1].txt")
        let folder = tree.url("Project Files")
        let file = tree.url("Sam's $(draft) [1].txt")
        let env = try IndependentEnvironment()
        let browser = BrowserViewController(services: env.services)
        _ = browser.view
        defer { browser.stopBackgroundWork() }
        browser.load(folder.deletingLastPathComponent())
        await browser.directoryReads.task?.value
        browser.select([folder, file])
        try #require(browser.selectedEntries.count == 2)
        let menu = browser.makeContextMenu()
        let command = try #require(menu.items.first { $0.action == StrataCommand.copyPathForTerminal.action })
        #expect(browser.validateMenuItem(command))
        browser.copyPathForTerminal(command)

        let pasteboard = env.services.clipboard.pasteboard
        let arguments = browser.selectedURLs.map { url in
            url.lastPathComponent == folder.lastPathComponent
                ? "'\(url.path)'"
                : #"'\#(url.deletingLastPathComponent().path)/Sam'\''s $(draft) [1].txt'"#
        }
        #expect(pasteboard.string(forType: .string) == arguments.joined(separator: " "))

        let revision = pasteboard.changeCount
        browser.select([])
        #expect(!browser.validateMenuItem(command))
        browser.copyPathForTerminal(command)
        #expect(pasteboard.changeCount == revision)
        #expect(!browser.makeContextMenu(background: true).items.contains { $0.action == command.action })
    }
}
