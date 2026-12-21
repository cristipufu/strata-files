import AppKit
import Testing
@testable import Strata
@testable import StrataDev
@testable import StrataModel

@MainActor struct DimIgnoredFilesTests {
    /// What's drawn faded in `view`: file icons and thumbnails are at 45%, in every view.
    private func faded(in view: NSView) -> Int {
        guard !view.isHidden else { return 0 }
        return (abs(view.alphaValue - 0.45) < 0.01 ? 1 : 0) + view.subviews.reduce(0) { $0 + faded(in: $1) }
    }

    private func wait(_ condition: () -> Bool) async throws -> Bool {
        for _ in 0..<150 {
            if condition() { return true }
            try await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    @Test func everyFileLooksTheSameUntilTurnedOn() throws {
        let preferences = try Prefs.isolated()
        var notices = 0
        let observer = preferences.notifications.addObserver(forName: .dimsIgnoredFilesChanged, object: preferences, queue: nil) { _ in
            MainActor.assumeIsolated { notices += 1 }
        }
        defer { preferences.notifications.removeObserver(observer) }
        #expect(!preferences.dimsIgnoredFiles)
        preferences.dimsIgnoredFiles = true
        preferences.dimsIgnoredFiles = true
        #expect(preferences.dimsIgnoredFiles && notices == 1)
        preferences.dimsIgnoredFiles = false
        #expect(!preferences.dimsIgnoredFiles && notices == 2)
    }

    @Test(arguments: [BrowserViewMode.list, .grid, .columns, .gallery])
    func turningItOnFadesIgnoredFilesAtOnceInEveryView(mode: BrowserViewMode) async throws {
        guard GitRunner.isAvailable else { return }
        let tree = try TestTree("repo/ignored.txt", "repo/kept.txt")
        try Data("ignored.txt\n".utf8).write(to: tree.url("repo/.gitignore"))
        let made = await GitRunner.run(["init", "-q"], in: tree.url("repo"), timeout: 10)
        try #require(made.succeeded)
        let environment = try IndependentEnvironment(git: GitStatusStore(isEnabled: true))
        let window = BrowserWindowController(location: tree.url("repo"), services: environment.services)
        window.split.splitView.autosaveName = nil
        window.window?.setFrameAutosaveName("")
        defer { window.close(); withExtendedLifetime(environment) {} }
        let browser = window.browser
        await browser.directoryReads.task?.value
        browser.setMode(mode, remember: false)
        let git = environment.services.git
        #expect(try await wait { git.isIgnored(tree.url("repo/ignored.txt")) })
        #expect(!git.isIgnored(tree.url("repo/kept.txt")))
        browser.view.layoutSubtreeIfNeeded()
        #expect(faded(in: browser.view) == 0)

        let item = StrataCommand.toggleDimIgnoredFiles.menuItem()
        #expect(browser.validateMenuItem(item) && item.state == .off)
        browser.toggleDimIgnoredFiles(nil)
        #expect(try await wait { browser.view.layoutSubtreeIfNeeded(); return faded(in: browser.view) > 0 })
        #expect(browser.validateMenuItem(item) && item.state == .on)

        browser.toggleDimIgnoredFiles(nil)
        #expect(try await wait { browser.view.layoutSubtreeIfNeeded(); return faded(in: browser.view) == 0 })
    }
}
