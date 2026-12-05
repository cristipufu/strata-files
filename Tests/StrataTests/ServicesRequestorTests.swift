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

    private func request(from responder: NSResponder?) -> (any NSServicesMenuRequestor)? {
        responder?.validRequestor(forSendType: .fileURL, returnType: nil) as? any NSServicesMenuRequestor
    }

    /// Ask the returned requestor to write to the board that AppKit would give it.
    private func sent(by request: (any NSServicesMenuRequestor)?) -> Set<String>? {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("existing contents", forType: .string)
        let revision = board.changeCount
        guard request?.writeSelection?(to: board, types: [.fileURL]) == true else {
            #expect(board.changeCount == revision)
            return nil
        }
        return (board.readObjects(forClasses: [NSURL.self]) as? [URL]).map { Set($0.map(resolved)) }
    }

    private func resolved(_ url: URL) -> String { url.resolvingSymlinksInPath().path }

    @Test func servicesGetTheSelectionInEveryViewAndNothingWithoutOne() async throws {
        let environment = try IndependentEnvironment()
        let tree = try TestTree("a.txt", "ab.txt", "b/", "b/c.txt")
        let window = BrowserWindowController(location: tree.root, secondPane: nil, services: environment.services)
        defer { window.close() }
        let browser = window.browser
        try await loaded(browser, items: 3)
        for mode in BrowserViewMode.ordered {
            browser.setMode(mode, remember: false)
            try #require(window.window?.makeFirstResponder(browser.focusView) == true)
            browser.select([tree.url("a.txt"), tree.url("b")])
            #expect(sent(by: request(from: window.window?.firstResponder)) == [resolved(tree.url("a.txt")), resolved(tree.url("b"))], "\(mode)")
        }
        browser.setMode(.list, remember: false)
        try #require(window.window?.makeFirstResponder(browser.focusView) == true)
        // Not the folder in its place: a refresh can empty the selection while the menu is open.
        browser.select([])
        #expect(request(from: browser) == nil)
        // Text and anything sent back are left to the text views.
        browser.select([tree.url("a.txt")])
        #expect(!(browser.validRequestor(forSendType: .string, returnType: nil) is FileServiceRequest))
        #expect(!(browser.validRequestor(forSendType: .fileURL, returnType: .fileURL) is FileServiceRequest))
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
        defer { window.close() }
        let browser = window.browser
        try await loaded(browser, items: 1)
        try #require(browser.isInsideArchive)
        try #require(window.window?.makeFirstResponder(browser.focusView) == true)
        browser.select([file])
        #expect(request(from: browser) == nil)
        #expect(sent(by: FileServiceRequest(.init(browser: browser, urls: browser.selectedURLs))) == nil)
        browser.select([])
        #expect(request(from: browser) == nil)
        #expect(TestTree.listing(of: top) == ["contents/", "contents/a.txt"])
    }

    @Test func mixedSearchResultsNeverExportManagedCopies() async throws {
        let env = try IndependentEnvironment()
        let tree = try TestTree("local.txt")
        let controller = BrowserWindowController(location: tree.root, services: env.services)
        defer { controller.close() }
        let browser = controller.browser
        try await loaded(browser, items: 1)
        let local = try #require(FileEntry(url: tree.url("local.txt")))
        let copies = env.services.copies
        for root in [copies.remoteCopies.root, copies.containerCopies.root, copies.clipboardRoot] {
            let cached = FileEntry(url: root.appending(path: "cached.txt"), values: URLResourceValues())
            browser.showResults([local, cached], total: 2)
            try #require(controller.window?.makeFirstResponder(browser.focusView) == true)
            browser.select([local.url, cached.url])
            try #require(browser.selectedURLs.count == 2)
            #expect(request(from: browser.focusView) == nil)
            let captured = FileServiceRequest(.init(browser: browser, urls: browser.selectedURLs))
            #expect(sent(by: captured) == nil)
            browser.select([local.url])
            #expect(sent(by: request(from: browser.focusView)) == [resolved(local.url)])
        }
    }

    @Test func aRightClickInTheOtherPanesListHandsItTheServices() async throws {
        let environment = try IndependentEnvironment()
        let tree = try TestTree("left/", "left/a.txt", "right/", "right/b.txt")
        let controller = BrowserWindowController(location: tree.url("left"), secondPane: tree.url("right"),
                                                 services: environment.services)
        defer { controller.close() }
        let window = try #require(controller.window)
        let first = controller.browser
        let other = try #require(controller.otherBrowser)
        try await loaded(controller.browser, items: 1)
        try await loaded(other, items: 1)
        other.setMode(.list, remember: false)
        first.select([tree.url("left/a.txt")])
        try #require(window.makeFirstResponder(first.focusView))
        window.contentView?.layoutSubtreeIfNeeded()
        let row = other.outlineView.rect(ofRow: 0)
        let event = try #require(NSEvent.mouseEvent(
            with: .rightMouseDown, location: other.outlineView.convert(NSPoint(x: row.midX, y: row.midY), to: nil), modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        let menu = try #require(other.outlineView.menu(for: event))
        menu.delegate?.menuWillOpen?(menu)
        #expect(window.firstResponder === other.outlineView)
        #expect(sent(by: request(from: window.firstResponder)) == [resolved(tree.url("right/b.txt"))])
        try #require(window.makeFirstResponder(first.focusView))
        #expect(request(from: window.firstResponder) == nil)
        menu.delegate?.menuDidClose?(menu)
        #expect(sent(by: request(from: window.firstResponder)) == [resolved(tree.url("left/a.txt"))])

        let editor = ResponderRefusingToResign()
        first.view.addSubview(editor)
        try #require(window.makeFirstResponder(editor))
        defer { editor.mayResign = true }
        #expect(other.outlineView.menu(for: event) == nil)
        #expect(window.firstResponder === editor)
        #expect(tree.snapshot() == ["left/", "left/a.txt", "right/", "right/b.txt"])
    }

    private final class ResponderRefusingToResign: NSView {
        var mayResign = false
        override var acceptsFirstResponder: Bool { true }
        override func resignFirstResponder() -> Bool { mayResign }
    }

    @Test func aGalleryRefreshCannotRedirectTheContextualService() async throws {
        let env = try IndependentEnvironment()
        let tree = try TestTree("a.txt", "b.txt")
        let controller = BrowserWindowController(location: tree.root, services: env.services)
        defer { controller.close() }
        let browser = controller.browser
        let window = try #require(controller.window)
        try await loaded(browser, items: 2)
        browser.setMode(.gallery, remember: false)
        try #require(window.makeFirstResponder(browser.focusView))
        browser.select([tree.url("a.txt")])
        let menu = browser.contextMenu()
        menu.delegate?.menuWillOpen?(menu)
        let captured = try #require(request(from: window.firstResponder))
        #expect(sent(by: captured) == [resolved(tree.url("a.txt"))])

        browser.gallery.setEntries([try #require(FileEntry(url: tree.url("b.txt")))])
        try #require(browser.selectedURLs.map(resolved) == [resolved(tree.url("b.txt"))])
        #expect(request(from: window.firstResponder) == nil)
        #expect(sent(by: captured) == nil)
        menu.delegate?.menuDidClose?(menu)

        // AppKit can dispatch a submenu item after the root menu has closed.
        let submenu = NSMenu()
        let parent = menu.addItem(withTitle: "Test submenu", action: nil, keyEquivalent: "")
        parent.submenu = submenu
        let action = MenuAction {
            #expect(self.request(from: window.firstResponder) == nil)
        }
        submenu.addItem(withTitle: "Test service", action: #selector(MenuAction.run), keyEquivalent: "").target = action
        submenu.performActionForItem(at: 0)
        #expect(action.calls == 1)
        #expect(sent(by: request(from: window.firstResponder)) == [resolved(tree.url("b.txt"))])
    }

    private final class MenuAction: NSObject {
        let action: () -> Void
        private(set) var calls = 0
        init(_ action: @escaping () -> Void) { self.action = action }
        @objc func run(_ sender: Any?) {
            calls += 1
            action()
        }
    }

    @Test func retainingAMenuAndServiceRequestDoesNotRetainThePane() throws {
        let env = try IndependentEnvironment()
        var pane: BrowserViewController? = BrowserViewController(services: env.services)
        let released = { [weak pane] in pane == nil }
        let selection = BrowserViewController.SelectionTarget(browser: try #require(pane), urls: [])
        let request = FileServiceRequest(selection)
        let menu = env.services.fileServiceMenus.menu(for: selection)
        menu.delegate?.menuWillOpen?(menu)
        pane = nil
        #expect(released())
        #expect(sent(by: request) == nil)
        menu.delegate?.menuDidClose?(menu)
    }

    @Test func aRequestFromBeforeItsTabWentToTheBackgroundHandsOverNothing() async throws {
        let env = try IndependentEnvironment()
        let tree = try TestTree("a/one.txt", "b/two.txt")
        let controller = BrowserWindowController(location: tree.url("a"), services: env.services)
        defer { controller.close() }
        let hidden = controller.browser
        try await loaded(hidden, items: 1)
        try #require(controller.window?.makeFirstResponder(hidden.focusView) == true)
        hidden.select([tree.url("a/one.txt")])
        let earlier = try #require(request(from: hidden.focusView))
        let shown = try #require(controller.openPaneTab(at: tree.url("b"), inSide: 0)).browser
        try await loaded(shown, items: 1)
        try #require(hidden.selectedURLs == [tree.url("a/one.txt")])
        #expect(sent(by: earlier) == nil)
        #expect(tree.snapshot() == ["a/", "a/one.txt", "b/", "b/two.txt"])
    }

    @Test func windowsSharingServicesCannotTakeOverAnotherWindowsMenu() async throws {
        let env = try IndependentEnvironment()
        let tree = try TestTree("first/a.txt", "second/b.txt")
        let first = BrowserWindowController(location: tree.url("first"), services: env.services)
        let second = BrowserWindowController(location: tree.url("second"), services: env.services)
        defer { first.close(); second.close() }
        for (window, file) in [(first, "first/a.txt"), (second, "second/b.txt")] {
            try await loaded(window.browser, items: 1)
            try #require(window.window?.makeFirstResponder(window.browser.focusView) == true)
            window.browser.select([tree.url(file)])
        }
        let earlier = first.browser.contextMenu(), later = second.browser.contextMenu()
        earlier.delegate?.menuWillOpen?(earlier)
        #expect(request(from: second.browser.focusView) == nil)
        later.delegate?.menuWillOpen?(later)
        earlier.delegate?.menuDidClose?(earlier)
        #expect(request(from: first.browser.focusView) == nil)
        #expect(sent(by: request(from: second.browser.focusView)) == [resolved(tree.url("second/b.txt"))])
        later.delegate?.menuDidClose?(later)
        #expect(sent(by: request(from: first.browser.focusView)) == [resolved(tree.url("first/a.txt"))])
    }

    @Test func loadingAndReturningToTheSameFolderInvalidateAnEarlierRequest() async throws {
        let reads = ControlledDirectoryReads()
        defer { reads.stop() }
        let env = try IndependentEnvironment(directories: reads.reader)
        let tree = try TestTree("left/a.txt", "right/b.txt")
        let left = tree.url("left"), right = tree.url("right")
        let a = try #require(FileEntry(url: tree.url("left/a.txt")))
        let b = try #require(FileEntry(url: tree.url("right/b.txt")))
        let controller = BrowserWindowController(location: left, services: env.services)
        defer { controller.close() }
        let browser = controller.browser
        let window = try #require(controller.window)
        try await reads.request(for: left).finish(.success([a]))
        try await loaded(browser, items: 1)
        browser.setMode(.list, remember: false)
        try #require(window.makeFirstResponder(browser.focusView))
        browser.select([a.url])
        let captured = try #require(request(from: window.firstResponder))
        controller.navigate(to: right)
        try #require(browser.isLoadingFolder && !browser.selectedURLs.isEmpty)
        #expect(request(from: window.firstResponder) == nil)
        #expect(sent(by: captured) == nil)
        try await reads.request(for: right).finish(.success([b]))
        try await loaded(browser, items: 1)
        controller.navigate(to: left)
        try await reads.request(for: left).finish(.success([a]))
        try await loaded(browser, items: 1)
        browser.select([a.url])
        #expect(sent(by: captured) == nil)
        let current = try #require(request(from: window.firstResponder))
        #expect(sent(by: current) == [resolved(a.url)])
        controller.close()
        #expect(sent(by: current) == nil)
    }
}
