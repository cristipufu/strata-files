import AppKit
import Testing
@testable import Strata
@testable import StrataFiles
@testable import StrataModel

struct SidebarSelectionTests {
    @Test func placesKeepEquivalentFolderNamesSeparateWhenHighlightingAndRemovingFavorites() async throws {
        let files = try TestTree("Home/", "untouched")
        let first = files.url("\u{212B}").lexicallyStandardized
        let second = files.url("\u{00C5}").lexicallyStandardized
        try #require(first != second && first.path == second.path)
        let environment = try IndependentEnvironment(readPlaces: { _ in .init() }, cloudFolders: {
            [CloudFolder(url: first, title: "First"), CloudFolder(url: second, title: "Second")]
        }, homeFolder: files.url("Home"))
        let preferences = environment.preferences
        preferences.sidebarShowsTree = false
        preferences.favoritePaths = [first.path]
        let sidebar = SidebarViewController(services: environment.services)
        sidebar.view.frame = NSRect(x: 0, y: 0, width: 260, height: 900)
        await sidebar.cloudRead?.value
        defer { withExtendedLifetime(environment) {} }

        sidebar.highlight(.folder(second))
        let outline = sidebar.outline
        let selected = try #require(outline.item(atRow: outline.selectedRow) as? SidebarItem)
        #expect(selected.url?.path.utf8.elementsEqual(second.path.utf8) == true)
        preferences.favoritePaths = [first.path, second.path]
        Places.removeFavorite(first, preferences: preferences, checks: environment.services.places)
        let saved = try #require(preferences.favoritePaths)
        #expect(saved.count == 1)
        #expect(saved.first?.utf8.elementsEqual(second.path.utf8) == true)
        #expect(files.snapshot() == ["Home/", "untouched"])
    }

    @Test(arguments: [BrowserViewMode.list, .grid, .columns, .gallery, .treemap])
    func typingFromEitherSidebarFiltersOnlyTheActivePane(_ mode: BrowserViewMode) async throws {
        let fixture = try NavigationFixture()
        defer { fixture.close() }
        let prefs = fixture.environment.preferences
        prefs.sidebarShowsTree = false
        let owner = fixture.delegate.openWindow(at: fixture.tree.url("one"), secondPane: fixture.tree.url("other"))
        let window = try #require(owner.window)
        let sidebar = owner.split.sidebar
        for (side, pane) in owner.panes.enumerated() {
            owner.activate(pane)
            pane.browser.setMode(mode, remember: false)
            await fixture.settle()
            let revision = pane.browser.navigationRevision
            try #require(window.makeFirstResponder(sidebar.outline))
            if side == 1 { prefs.sidebarShowsTree = true }
            let outline = try #require(window.firstResponder as? SidebarOutlineView)
            #expect((outline === sidebar.outline) == (side == 0))
            for (letter, code) in [("d", UInt16(2)), ("i", UInt16(34))] {
                try type(letter, code: code, in: window)
                try #require(window.firstResponder === pane.browser.focusView)
            }
            #expect(pane.browser.filter == "di")
            #expect(pane.browser.navigationRevision == revision)
            #expect(owner.panes[1 - side].browser.filter.isEmpty)
            pane.browser.clearFilter()
        }
        #expect(fixture.tree.snapshot() == fixture.before)
    }

    @Test func typingFromTheSidebarUsesNativeSelectionInADeeperColumn() async throws {
        let fixture = try NavigationFixture()
        defer { fixture.close() }
        let owner = fixture.delegate.openWindow(at: fixture.tree.url("one"))
        let window = try #require(owner.window)
        await fixture.settle()
        let browser = owner.browser
        browser.setMode(.columns, remember: false)
        browser.select([fixture.tree.url("one/two")])
        let column = try #require(fixture.columns(in: browser).first { !$0.isRoot })
        await column.directoryReads.task?.value
        try #require(window.makeFirstResponder(column.tableView))
        try #require(column.selectedEntries.isEmpty)
        try #require(window.makeFirstResponder(owner.split.sidebar.outline))

        try type("n", code: 45, in: window)

        #expect(window.firstResponder === column.tableView)
        #expect(column.selectedEntries.map { $0.url.lastPathComponent } == ["nested.txt"])
        #expect(browser.filter.isEmpty)
        #expect(fixture.tree.snapshot() == fixture.before)
    }

    @Test func typingFromTheSidebarKeepsItsFocusWhenTheFileViewCannotTakeIt() async throws {
        let fixture = try NavigationFixture()
        defer { fixture.close() }
        let owner = fixture.delegate.openWindow(at: fixture.tree.url("one"))
        let window = try #require(owner.window)
        await fixture.settle()
        let browser = owner.browser, outline = owner.split.sidebar.outline
        let revision = browser.navigationRevision, selected = outline.selectedRowIndexes
        browser.focusView.isHidden = true
        defer { browser.focusView.isHidden = false }
        try #require(window.makeFirstResponder(outline))

        try type("d", code: 2, in: window)

        #expect(window.firstResponder === outline)
        #expect(outline.selectedRowIndexes == selected)
        #expect(browser.filter.isEmpty)
        #expect(browser.navigationRevision == revision)
        #expect(fixture.tree.snapshot() == fixture.before)
    }

    @Test func onlyAShownFileViewInTheSameWindowTakesTypingFromTheSidebar() {
        let window = NSWindow(contentRect: .zero, styleMask: [], backing: .buffered, defer: true)
        let other = NSWindow(contentRect: .zero, styleMask: [], backing: .buffered, defer: true)
        let table = Focusable(), hidden = Focusable(), plain = NSView(), elsewhere = Focusable()
        let container = NSView()
        container.addSubview(table)
        container.addSubview(hidden)
        container.addSubview(plain)
        window.contentView = container
        other.contentView = elsewhere
        hidden.isHidden = true

        #expect(SidebarOutlineView.canTakeTyping(table, in: window))
        #expect(!SidebarOutlineView.canTakeTyping(hidden, in: window))
        #expect(!SidebarOutlineView.canTakeTyping(plain, in: window))
        #expect(!SidebarOutlineView.canTakeTyping(elsewhere, in: window))
        #expect(!SidebarOutlineView.canTakeTyping(Focusable(), in: window))
    }

    private func type(_ letter: String, code: UInt16, in window: NSWindow) throws {
        let key = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: letter,
            charactersIgnoringModifiers: letter, isARepeat: false, keyCode: code))
        window.firstResponder?.keyDown(with: key)
    }

    private final class Focusable: NSView {
        override var acceptsFirstResponder: Bool { true }
    }

    @Test func duplicateLocationsKeepTheChosenSectionAcrossNavigationAndRebuilds() async throws {
        let tree = try TestTree("OrbStack/", "other/"), environment = try IndependentEnvironment()
        let base = environment.services, folder = tree.url("OrbStack")
        base.visits.record(folder)
        let services = BrowserServices.configured(transfers: base.transfers, visits: base.visits, windows: .headless,
            remote: base.remote, containers: base.containers, containerStore: base.containerStore, clipboard: base.clipboard,
            cloudFolders: { [CloudFolder(url: folder, title: "OrbStack")] })
        let sidebar = SidebarViewController(services: services)
        sidebar.view.frame = NSRect(x: 0, y: 0, width: 260, height: 900)
        await sidebar.cloudRead?.value
        var navigations = 0
        sidebar.onSelect = { [weak sidebar] target in navigations += 1; sidebar?.highlight(target) }
        func row(in section: String) throws -> Int {
            let group = try #require(sidebar.sections.first { $0.id == section })
            let item = try #require(group.items.first { $0.url?.lexicallyStandardized.fileViewKey == folder.lexicallyStandardized.fileViewKey }, "Missing fixture in \(section)")
            let row = sidebar.outline.row(forItem: item)
            try #require(row >= 0)
            return row
        }
        for section in ["locations", "frequent", "locations"] {
            sidebar.outline.selectRowIndexes([try row(in: section)], byExtendingSelection: false)
            #expect(sidebar.outline.selectedRow == (try row(in: section)))
            let clicked = navigations
            sidebar.highlight(.folder(folder))
            sidebar.reload()
            #expect(sidebar.outline.selectedRow == (try row(in: section)))
            #expect(navigations == clicked, "Rebuilding and highlighting must not navigate again")
            sidebar.highlight(.recents)
            sidebar.highlight(.folder(folder))
            #expect(sidebar.outline.selectedRow == (try row(in: section)))
        }
        let locations = try #require(sidebar.sections.first { $0.id == "locations" })
        environment.preferences.sidebarSectionOrder = ["locations", "frequent"]
        func hover(_ row: Int) -> Int? {
            let frame = sidebar.outline.rect(ofRow: row)
            return sidebar.row(for: folder, at: NSPoint(x: frame.midX, y: frame.midY))
        }
        for id in ["locations", "frequent"] {
            let hovered = try row(in: id)
            #expect(hover(hovered) == hovered)
        }
        #expect(hover(sidebar.outline.row(forItem: locations)) == nil)
        sidebar.outline.collapseItem(locations)
        let clicked = navigations
        sidebar.highlight(.folder(folder))
        #expect(sidebar.outline.selectedRow == (try row(in: "frequent")))
        let hovered = try row(in: "frequent")
        #expect(hover(hovered) == hovered)
        #expect(navigations == clicked)
        sidebar.outline.expandItem(locations)
        sidebar.highlight(.folder(folder))
        #expect(sidebar.outline.selectedRow == (try row(in: "locations")))
        sidebar.onSelect = nil
        #expect(tree.snapshot() == ["OrbStack/", "other/"])
        withExtendedLifetime(environment) {}
    }
}
