import AppKit
import Testing
@testable import Strata
@testable import StrataFiles
@testable import StrataModel

/// macOS Services get exactly the files a pane offers them: its selection in any view, nothing without one, and nothing
/// from inside a copy.
@MainActor struct ServicesRequestorTests {
    private func loaded(_ browser: BrowserViewController, items: Int) async throws {
        await browser.directoryReads.task?.value
        try #require(browser.isLoaded && !browser.isLoadingFolder && browser.itemCount == items,
                     "The temporary browser did not apply its completed read.")
    }

    /// The paths a service would receive, resolved: a pane spells its folder without `/private`.
    private func sent(by browser: BrowserViewController) -> Set<String>? {
        guard browser.validRequestor(forSendType: .fileURL, returnType: nil) as? BrowserViewController === browser
        else { return nil }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        guard browser.writeSelection(to: board, types: [.fileURL]) else { return nil }
        return (board.readObjects(forClasses: [NSURL.self]) as? [URL]).map { Set($0.map(resolved)) }
    }

    private func resolved(_ url: URL) -> String { url.resolvingSymlinksInPath().path }

    @Test func servicesGetTheSelectionInEveryViewAndNothingWithoutOne() async throws {
        let environment = try IndependentEnvironment()
        let tree = try TestTree("a.txt", "ab.txt", "b/", "b/c.txt")
        let window = BrowserWindowController(location: tree.root, secondPane: nil, services: environment.services)
        let browser = window.browser
        try await loaded(browser, items: 3)
        for mode in [BrowserViewMode.list, .grid, .columns, .gallery] {
            browser.setMode(mode, remember: false)
            browser.select([tree.url("a.txt"), tree.url("b")])
            #expect(sent(by: browser) == [resolved(tree.url("a.txt")), resolved(tree.url("b"))], "\(mode)")
        }
        browser.setMode(.list, remember: false)
        // Not the folder in its place: a refresh can empty the selection while the menu is open.
        browser.select([])
        #expect(sent(by: browser) == nil)
        // Text and anything sent back are left to the text views.
        #expect(browser.validRequestor(forSendType: .string, returnType: nil) as? BrowserViewController !== browser)
        #expect(browser.validRequestor(forSendType: .fileURL, returnType: .fileURL) as? BrowserViewController !== browser)
        #expect(tree.snapshot() == ["a.txt", "ab.txt", "b/", "b/c.txt"])
    }

    @Test func servicesGetNothingFromInsideAnArchiveCopy() async throws {
        let environment = try IndependentEnvironment()
        let top = ArchiveCache.root.appending(path: "services-\(UUID().uuidString)")
        let folder = top.appending(path: "contents")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: top) }
        let file = folder.appending(path: "a.txt")
        try Data("archive".utf8).write(to: file)
        let window = BrowserWindowController(location: folder, secondPane: nil, services: environment.services)
        let browser = window.browser
        try await loaded(browser, items: 1)
        try #require(browser.isInsideArchive)
        browser.select([file])
        #expect(sent(by: browser) == nil)
        browser.select([])
        #expect(sent(by: browser) == nil)
        #expect(browser.writeSelection(to: .withUniqueName(), types: [.fileURL]) == false)
        #expect(TestTree.listing(of: top) == ["contents/", "contents/a.txt"])
    }

    @Test func aRightClickInTheOtherPanesListHandsItTheServices() async throws {
        let environment = try IndependentEnvironment()
        let tree = try TestTree("left/", "left/a.txt", "right/", "right/b.txt")
        let controller = BrowserWindowController(location: tree.url("left"), secondPane: tree.url("right"),
                                                 services: environment.services)
        let window = try #require(controller.window)
        let other = try #require(controller.otherBrowser)
        try await loaded(controller.browser, items: 1)
        try await loaded(other, items: 1)
        other.setMode(.list, remember: false)
        window.makeFirstResponder(controller.browser.focusView)
        let event = try #require(NSEvent.mouseEvent(
            with: .rightMouseDown, location: other.outlineView.convert(NSPoint(x: 1, y: 1), to: nil), modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        _ = other.outlineView.menu(for: event)
        #expect(window.firstResponder === other.outlineView)
        #expect(tree.snapshot() == ["left/", "left/a.txt", "right/", "right/b.txt"])
    }
}
