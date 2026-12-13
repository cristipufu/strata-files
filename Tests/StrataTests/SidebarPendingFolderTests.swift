import AppKit
import Testing
@testable import Strata
@testable import StrataModel

@MainActor struct SidebarPendingFolderTests {
    private let reads = ControlledDirectoryReads()
    private let fixture: NavigationFixture
    private var tree: TestTree { fixture.tree }
    private var source: URL { tree.url("one") }
    private var destination: URL { tree.url("other") }
    private var prefs: Prefs { fixture.environment.preferences }

    init() throws {
        fixture = try NavigationFixture(reader: reads.reader)
        prefs.sidebarShowsTree = false
    }

    private func close() {
        reads.stop()
        fixture.close()
    }

    private func deliver(_ entries: [FileEntry], for folder: URL, to browser: BrowserViewController) async throws {
        let task = try #require(browser.directoryReads.task)
        try await reads.request(for: folder).finish(.success(entries))
        await task.value
    }

    private func openSource(in mode: BrowserViewMode) async throws -> (BrowserWindowController, NSWindow, FileEntry) {
        prefs.viewMode = mode.rawValue
        let owner = fixture.delegate.openWindow(at: source)
        let window = try #require(owner.window)
        let folder = try #require(FileEntry(url: tree.url("one/two")))
        try await deliver([folder], for: source, to: owner.browser)
        return (owner, window, folder)
    }

    private func chooseFavorite(in owner: BrowserWindowController, window: NSWindow) throws {
        let sidebar = owner.split.sidebar, outline = sidebar.outline
        let favorite = try #require(sidebar.sections.flatMap(\.items).first {
            $0.url?.lexicallyStandardized.fileViewKey == destination.lexicallyStandardized.fileViewKey
        })
        let row = outline.row(forItem: favorite)
        try #require(row >= 0)
        outline.selectRowIndexes([row], byExtendingSelection: false)
        try #require(owner.location.lexicallyStandardized.fileViewKey == destination.lexicallyStandardized.fileViewKey)
        try #require(window.makeFirstResponder(outline) && window.firstResponder === outline)
    }

    @Test(arguments: [BrowserViewMode.list, .grid, .columns, .gallery, .treemap])
    func typingCannotOpenAnItemFromThePreviousFolder(_ mode: BrowserViewMode) async throws {
        defer { close() }
        try tree.add(["other/twin.txt"])
        let before = tree.snapshot()
        let match = try #require(FileEntry(url: tree.url("other/twin.txt")))
        let unrelated = try #require(FileEntry(url: tree.url("other/note.txt")))
        prefs.returnOpens = true
        prefs.favoritePaths = [destination.path]
        let (owner, window, previous) = try await openSource(in: mode)
        let browser = owner.browser
        try chooseFavorite(in: owner, window: window)
        try #require(browser.isLoadingFolder && browser.effectiveMode == mode)

        // Stay in this event turn while AppKit can still show the previous folder's rows.
        let revision = browser.navigationRevision, selection = browser.selectedURLs
        try press("t", code: 17, in: window)
        try #require(window.firstResponder === browser.focusView)
        try press("w", code: 13, in: window)
        #expect(browser.filtering.typed == "tw" && browser.filter.isEmpty)
        #expect(browser.selectedURLs == selection)
        #expect(owner.pane.columnLocation?.fileViewKey != previous.url.fileViewKey)
        try #require(browser.selectedEntries.allSatisfy { $0.isFolder })
        try press("\r", code: KeyCode.returnKey, in: window)
        try #require(browser.navigationRevision == revision)
        #expect(owner.location.lexicallyStandardized.fileViewKey == destination.lexicallyStandardized.fileViewKey)

        try await deliver([unrelated, match], for: destination, to: browser)
        #expect(browser.filter == "tw")
        #expect(browser.visibleRows.map(\.url) == [match.url])
        #expect(browser.selectedURLs == [match.url])
        #expect(browser.navigationRevision == revision)
        #expect(tree.snapshot() == before)
    }

    @Test(arguments: [false, true])
    func typingAfterLeavingADeeperColumnUsesTheNewRoot(returningFromResults: Bool) async throws {
        defer { close() }
        let nested = try #require(FileEntry(url: tree.url("one/two/nested.txt")))
        let match = try #require(FileEntry(url: tree.url(returningFromResults ? "one/second.txt" : "other/note.txt")))
        let (owner, window, folder) = try await openSource(in: .columns)
        let browser = owner.browser
        let current = try #require(browser.directory)
        let target = returningFromResults ? current : destination
        browser.select([folder.url])
        let deep = try #require(fixture.columns(in: browser).first { !$0.isRoot })
        try await reads.request(for: folder.url).finish(.success([nested]))
        await deep.directoryReads.task?.value
        try #require(window.makeFirstResponder(deep.tableView))

        let sidebar = owner.split.sidebar
        if returningFromResults {
            browser.showResults([nested], total: 1)
            browser.load(target)
        } else {
            sidebar.onSelect?(.folder(target))
        }
        try #require(browser.isLoadingFolder && browser.effectiveMode == .columns)
        try #require(window.makeFirstResponder(sidebar.outline))
        try press("n", code: 45, in: window)
        #expect(window.firstResponder === browser.focusView && browser.focusView !== deep.tableView)
        #expect(deep.selectedEntries.isEmpty)
        #expect(browser.filtering.typed == "n")
        try await deliver([match], for: target, to: browser)
        #expect(browser.filter == "n" && browser.selectedURLs == [match.url])
        #expect(tree.snapshot() == fixture.before)
    }

    @Test(arguments: [true, false])
    func returnAndSpaceIgnoreTheOldSelectionWhileLoading(returnOpens: Bool) async throws {
        defer { close() }
        prefs.returnOpens = returnOpens
        prefs.useSystemQuickLook = false
        try tree.add(["other/target/keep.txt"])
        let before = tree.snapshot()
        let match = try #require(FileEntry(url: tree.url("other/target")))
        let (owner, window, folder) = try await openSource(in: .list)
        let browser = owner.browser
        browser.select([folder.url])
        owner.split.sidebar.onSelect?(.folder(destination))
        try #require(browser.isLoadingFolder && browser.selectedURLs == [folder.url])
        try #require(window.makeFirstResponder(browser.focusView))
        let revision = browser.navigationRevision
        try press(" ", code: KeyCode.space, in: window)
        #expect(!browser.services.previews.isOpen)
        try press("t", code: 17, in: window)
        try press("\r", code: KeyCode.returnKey, in: window)
        try #require(browser.navigationRevision == revision && browser.filtering.typed == "t")
        try #require(!browser.inlineRename.isEditing)

        try await deliver([match], for: destination, to: browser)
        try #require(browser.selectedURLs == [match.url] && match.isFolder)
        #expect(browser.navigationRevision == revision)
        try press("\r", code: KeyCode.returnKey, in: window)
        #expect(owner.location.lexicallyStandardized.fileViewKey == match.url.lexicallyStandardized.fileViewKey)
        #expect(tree.snapshot() == before)
    }

    @Test func initialTypingStaysInItsOwnPaneAcrossFocusAndReadChanges() async throws {
        defer { close() }
        prefs.viewMode = BrowserViewMode.columns.rawValue
        let file = try #require(FileEntry(url: tree.url("one/file.txt")))
        let other = try #require(FileEntry(url: tree.url("one/second.txt")))
        let owner = fixture.delegate.openWindow(at: source, secondPane: destination)
        let window = try #require(owner.window)
        let pane = owner.panes[0], second = owner.panes[1]
        owner.activate(pane)
        let browser = pane.browser
        let first = try await reads.request(for: source)
        let replaced = browser.directoryReads.task
        try #require(window.makeFirstResponder(owner.split.sidebar.outline))
        try press("f", code: 3, in: window)
        try #require(window.firstResponder === browser.focusView)
        try press(" ", code: KeyCode.space, in: window)
        #expect(browser.filtering.typed == "f ")
        try press("\u{7f}", code: KeyCode.delete, in: window)
        try press("i", code: 34, in: window)
        #expect(browser.filtering.typed == "fi" && browser.filter.isEmpty)
        browser.refresh()
        owner.activate(second)
        try #require(window.makeFirstResponder(second.browser.focusView))

        first.finish(.success([other]))
        await replaced?.value
        #expect(browser.filtering.typed == "fi" && browser.filter.isEmpty)
        try await deliver([other, file], for: source, to: browser)
        #expect(browser.filter == "fi" && browser.selectedURLs == [file.url])
        #expect(owner.pane === second && window.firstResponder === second.browser.focusView)
        #expect(second.browser.filtering.typed.isEmpty)
        #expect(tree.snapshot() == fixture.before)
    }

    @Test func aPendingQueryEndsWithItsVisit() async throws {
        defer { close() }
        let file = try #require(FileEntry(url: tree.url("one/file.txt")))
        let browser = fixture.delegate.openWindow(at: source).browser
        let old = try await reads.request(for: source)
        let oldTask = browser.directoryReads.task
        #expect(browser.handle(.type("x")) && browser.handle(.escape))
        #expect(browser.filtering.typed.isEmpty)
        #expect(browser.handle(.type("f")))
        browser.load(destination)
        #expect(browser.filtering.typed.isEmpty)
        #expect(browser.handle(.type("n")))
        old.finish(.success([file]))
        await oldTask?.value
        #expect(browser.filtering.typed == "n" && browser.filter.isEmpty)
        try await reads.request(for: destination).finish(.failure(CocoaError(.fileReadNoPermission)))
        await browser.directoryReads.task?.value
        #expect(browser.loadError != nil && browser.filtering.typed.isEmpty)

        browser.load(source)
        #expect(browser.handle(.type("x")))
        browser.showResults([file], total: 1)
        #expect(browser.filtering.typed.isEmpty && browser.visibleRows.map(\.url) == [file.url])
        browser.load(destination)
        #expect(browser.handle(.type("x")))
        browser.stopBackgroundWork()
        #expect(browser.filtering.typed.isEmpty)
        #expect(tree.snapshot() == fixture.before)
    }

    private func press(_ text: String, code: UInt16, in window: NSWindow) throws {
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: text,
            charactersIgnoringModifiers: text, isARepeat: false, keyCode: code))
        window.sendEvent(event)
    }
}
