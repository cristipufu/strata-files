import AppKit
import Testing
@testable import Strata
@testable import StrataFiles
@testable import StrataModel
@testable import StrataQueue

private extension BrowserSelectionFixture {
    func item() throws -> NSMenuItem {
        let menu = try selectionMenu()
        return try #require(menu.items.first { $0.action == #selector(BrowserViewController.newFolderInside(_:)) })
    }

    func ask(for folder: URL, name: String = "Red") async throws -> RecordingWindows.Alert {
        browser.select([folder])
        let item = try item()
        try #require(browser.validateMenuItem(item))
        let previous = windows.alerts.count
        browser.newFolderInside(item)
        await browser.commandWork?.value
        try #require(windows.alerts.count == previous + 1)
        let question = try #require(windows.alerts.last)
        let field = try #require(question.accessoryView as? NSTextField)
        #expect(question.window === owner.window && question.message.contains(folder.lastPathComponent))
        field.stringValue = name
        return question
    }
}

@MainActor struct NewFolderInsideTests {
    @Test(arguments: [BrowserViewMode.list, .grid, .columns, .gallery, .treemap])
    func chosenFolderStaysWithItsPaneAndView(_ mode: BrowserViewMode) async throws {
        let tree = try TestTree("left/Nature/clip", "left/Naturex/other", "right/Nature/clip")
        let before = tree.snapshot()
        let fixture = try await BrowserSelectionFixture(tree.url("left"), other: tree.url("right"))
        defer { fixture.windows.detach() }
        let source = fixture.browser, other = try #require(fixture.owner.otherBrowser)
        await other.directoryReads.task?.value
        source.setMode(mode, remember: false)
        let selected = tree.url("left/Nature")
        let sheet = try await fixture.ask(for: selected, name: "Réd 100%")
        fixture.owner.window?.makeFirstResponder(other.focusView)
        other.select([tree.url("right/Nature")])
        sheet.answer(.alertFirstButtonReturn)
        sheet.answer(.alertFirstButtonReturn)
        await source.commandWork?.value
        await source.directoryReads.task?.value
        #expect(tree.snapshot() == (before + ["left/Nature/Réd 100%/"]).sorted())
        #expect(fixture.history.entries.map(\.created) == [[tree.url("left/Nature/Réd 100%").path]])
        #expect(source.directory?.fileViewKey == tree.url("left").fileViewKey)
        #expect(source.selectedURLs.map(\.fileViewKey) == [selected.fileViewKey])
        #expect(other.selectedURLs.map(\.fileViewKey) == [tree.url("right/Nature").fileViewKey])
        #expect(fixture.windows.alerts.count == 1)
    }

    @Test(arguments: [false, true])
    func expandedRowsAndResultsKeepTheSelectedPath(results: Bool) async throws {
        let tree = try TestTree("Nature/file", "Footage/Nature/clip", "Footage/Naturex/keep")
        let fixture = try await BrowserSelectionFixture(tree.root)
        defer { fixture.windows.detach() }
        let browser = fixture.browser, selected = tree.url("Footage/Nature")
        if results {
            let hits = try [tree.url("Nature"), selected].map { url in try #require(FileEntry(url: url)) }
            browser.showResults(hits, total: hits.count)
        } else {
            let node = try #require(browser.node(for: tree.url("Footage")))
            browser.outlineView.expandItem(node)
            await browser.loading.loadChildren(of: node, showHidden: false, applications: .standard) { _ in }.value
        }
        let before = tree.snapshot()
        let sheet = try await fixture.ask(for: selected)
        sheet.answer(.alertFirstButtonReturn)
        await browser.commandWork?.value
        #expect(browser.isShowingResults == results)
        #expect(tree.snapshot() == (before + ["Footage/Nature/Red/"]).sorted())
    }

    @Test func aDeeperColumnCreatesInsideOnlyItsSelection() async throws {
        let tree = try TestTree("Nature/file", "Footage/Nature/file", "Footage/Naturex/keep")
        let before = tree.snapshot()
        let fixture = try await BrowserSelectionFixture(tree.root)
        defer { fixture.windows.detach() }
        let browser = fixture.browser
        browser.setMode(.columns, remember: false)
        browser.select([tree.url("Footage")])
        let scroll = try #require(browser.columns.view as? NSScrollView)
        let pane = try #require(scroll.documentView?.subviews.compactMap { $0 as? ColumnPane }.first { !$0.isRoot })
        await pane.directoryReads.task?.value
        let selected = tree.url("Footage/Nature")
        let sheet = try await fixture.ask(for: selected)
        sheet.answer(.alertFirstButtonReturn)
        await browser.commandWork?.value
        await browser.directoryReads.task?.value
        await pane.directoryReads.task?.value
        #expect(browser.selectedURLs.map(\.fileViewKey) == [selected.fileViewKey])
        #expect(tree.snapshot() == (before + ["Footage/Nature/Red/"]).sorted())
    }

    @Test func staleMenuAndLateApprovalsCannotChangeFiles() async throws {
        enum Dismissal: CaseIterable { case cancel, changeSelection, navigate, hideTab, changeView, close }
        let tree = try TestTree("Nature/clip", "Other/clip")
        let before = tree.snapshot()
        let fixture = try await BrowserSelectionFixture(tree.root)
        defer { fixture.windows.detach() }
        let browser = fixture.browser, selected = tree.url("Nature")
        browser.select([selected])
        let stale = try fixture.item()
        browser.select([tree.url("Other")])
        #expect(!browser.validateMenuItem(stale))
        browser.newFolderInside(stale)
        await browser.commandWork?.value
        #expect(fixture.windows.alerts.isEmpty)
        for action in Dismissal.allCases {
            let sheet = try await fixture.ask(for: selected)
            switch action {
            case .cancel: sheet.answer(.alertSecondButtonReturn)
            case .changeSelection:
                browser.select([tree.url("Other")])
                browser.select([selected])
            case .navigate: browser.noteNavigationContextChanged()
            case .hideTab: browser.tabWillHide()
            case .changeView: browser.setMode(.grid, remember: false)
            case .close: browser.stopBackgroundWork()
            }
            sheet.answer(.alertFirstButtonReturn)
            await browser.commandWork?.value
            #expect(fixture.history.entries.isEmpty, "\(action)")
            #expect(tree.snapshot() == before, "\(action)")
        }
    }

    @Test func anOldDirectoryCheckCannotOpenOrDismissTheNewerSheet() async throws {
        let tree = try TestTree("Nature/", "Other/")
        let before = tree.snapshot()
        let fixture = try await BrowserSelectionFixture(tree.root)
        defer { fixture.windows.detach() }
        let browser = fixture.browser, selected = tree.url("Nature")
        let gate = PreviewReadGate<ChosenFile>()
        browser.select([selected])
        let url = try #require(browser.selectedURLs.first)
        browser.localCommands.newFolderInside.begin(in: url, present: fixture.windows.boundary.sheet) { _ in
            try await gate.read()
        }
        let old = try #require(browser.commandWork)
        await gate.waitUntilStarted()
        let sheet = try await fixture.ask(for: tree.url("Other"))
        #expect(old.isCancelled)
        gate.finish(.failure(POSIXError(.ESTALE)))
        await old.value
        #expect(fixture.windows.alerts.count == 1)
        sheet.answer(.alertFirstButtonReturn)
        await browser.commandWork?.value
        #expect(tree.snapshot() == (before + ["Other/Red/"]).sorted())
    }

    @Test func aCachedListingNeverMakesALinkIntoADestination() async throws {
        let tree = try TestTree("Nature/clip", "Other/keep")
        let fixture = try await BrowserSelectionFixture(tree.root)
        defer { fixture.windows.detach() }
        let browser = fixture.browser
        browser.watching.stop()
        browser.select([tree.url("Nature")])
        let item = try fixture.item()
        try FileManager.default.moveItem(at: tree.url("Nature"), to: tree.url("Original"))
        try tree.add(["Nature -> Other"])
        try #require(browser.selectedEntries.first?.isSymlink == false)
        let before = tree.snapshot()
        browser.newFolderInside(item)
        await browser.commandWork?.value
        #expect(!fixture.windows.alerts.contains { $0.accessoryView is NSTextField })
        #expect(fixture.history.entries.isEmpty)
        #expect(tree.snapshot() == before)
    }

    @Test func replacingTheFolderWhileNamingAChildRefusesTheWrite() async throws {
        let tree = try TestTree("Nature/clip", "Other/keep")
        let fixture = try await BrowserSelectionFixture(tree.root)
        defer { fixture.windows.detach() }
        fixture.browser.watching.stop()
        let sheet = try await fixture.ask(for: tree.url("Nature"))
        try FileManager.default.moveItem(at: tree.url("Nature"), to: tree.url("Original"))
        try tree.add(["Nature/replacement"])
        let before = tree.snapshot()
        sheet.answer(.alertFirstButtonReturn)
        await fixture.browser.commandWork?.value
        #expect(fixture.windows.alerts.count == 2)
        #expect(fixture.history.entries.isEmpty)
        #expect(tree.snapshot() == before)
    }
}
