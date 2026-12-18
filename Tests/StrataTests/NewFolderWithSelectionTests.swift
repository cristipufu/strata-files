import AppKit
import Testing
@testable import Strata
@testable import StrataFiles
@testable import StrataQueue

@MainActor struct NewFolderWithSelectionTests {
    private let command = StrataCommand.newFolderWithSelection

    private func start(_ fixture: BrowserSelectionFixture, picking urls: [URL]) async throws -> String {
        let browser = fixture.browser
        browser.select(urls)
        let menu = try fixture.selectionMenu()
        let item = try #require(menu.items.first { $0.action == command.action })
        try #require(browser.validateMenuItem(item))
        #expect(item.target === browser)
        #expect(Set(browser.selectedURLs.map(\.fileViewKey)) == Set(urls.map(\.fileViewKey)))
        let main = command.menuItem()
        #expect(browser.validateMenuItem(main) && main.title == item.title)
        let palette = try #require(fixture.owner.commandItems().first { $0.commandID == command.id })
        #expect(palette.title == item.title)
        if urls.count == 1 { #expect(item.title.contains(urls[0].lastPathComponent)) }
        else { #expect(item.title.contains(String(urls.count))) }
        browser.newFolderWithSelection(item)
        await browser.commandWork?.value
        await browser.directoryReads.task?.value
        try #require(fixture.windows.alerts.isEmpty && fixture.windows.sheets.isEmpty)
        let path = try #require(fixture.history.entries.first?.containers.first)
        return (path as NSString).lastPathComponent
    }

    private func editor(in fixture: BrowserSelectionFixture, showing name: String) throws -> NSTextView {
        let editor = try #require(fixture.owner.window?.firstResponder as? NSTextView)
        #expect(editor.string == name)
        #expect(editor.selectedRange() == NSRange(location: 0, length: (name as NSString).length))
        return editor
    }

    private func finish(_ editor: NSTextView, in fixture: BrowserSelectionFixture, name: String) async {
        editor.string = name
        fixture.owner.window?.makeFirstResponder(fixture.browser.focusView)
        await fixture.browser.commandWork?.value
        await fixture.browser.directoryReads.task?.value
    }

    private func openChildColumn(_ parent: URL, in browser: BrowserViewController) async throws -> ColumnPane {
        browser.select([parent])
        let scroll = try #require(browser.columns.view as? NSScrollView)
        let child = try #require(scroll.documentView?.subviews.compactMap { $0 as? ColumnPane }.first { !$0.isRoot })
        await child.directoryReads.task?.value
        return child
    }

    @Test(arguments: [BrowserViewMode.list, .grid, .columns, .gallery])
    func inlineNamingWrapsTheSelectionInItsOwnPane(_ mode: BrowserViewMode) async throws {
        let tree = try TestTree("left/a.txt", "left/ab.txt", "left/b.txt", "right/a.txt", "right/b.txt")
        let before = tree.snapshot()
        let fixture = try await BrowserSelectionFixture(tree.url("left"), other: tree.url("right"))
        defer { fixture.windows.detach() }
        let browser = fixture.browser, other = try #require(fixture.owner.otherBrowser)
        await other.directoryReads.task?.value
        other.select([tree.url("right/a.txt")])
        browser.setMode(mode, remember: false)
        let name = try await start(fixture, picking: [tree.url("left/a.txt"), tree.url("left/b.txt")])
        #expect(browser.selectedURLs.map(\.fileViewKey) == [tree.url("left/" + name).fileViewKey])
        let field = try editor(in: fixture, showing: name)
        await finish(field, in: fixture, name: "Papers")
        #expect(tree.snapshot() == ["left/", "left/Papers/", "left/Papers/a.txt", "left/Papers/b.txt", "left/ab.txt",
                                    "right/", "right/a.txt", "right/b.txt"].sorted())
        #expect(fixture.history.entries.count == 1 && fixture.history.entries.first?.containers == [tree.url("left/Papers").path])
        #expect(browser.selectedURLs.map(\.fileViewKey) == [tree.url("left/Papers").fileViewKey])
        #expect(other.selectedURLs.map(\.fileViewKey) == [tree.url("right/a.txt").fileViewKey])
        let entry = try #require(fixture.history.entries.first)
        try await fixture.history.undo(entry, undoManager: nil)
        #expect(tree.snapshot() == before)
    }

    @Test(arguments: [BrowserViewMode.list, .grid, .columns, .gallery], [false, true])
    func returnAndEscapeKeepOneNativeUndo(_ mode: BrowserViewMode, escape: Bool) async throws {
        let tree = try TestTree("a", "ab", "b")
        let fixture = try await BrowserSelectionFixture(tree.root)
        defer { fixture.windows.detach() }
        let browser = fixture.browser, before = tree.snapshot()
        browser.setMode(mode, remember: false)
        let suggested = try await start(fixture, picking: [tree.url("a"), tree.url("b")])
        let field = try editor(in: fixture, showing: suggested)
        field.insertText("Papers", replacementRange: field.selectedRange())
        field.doCommand(by: escape ? #selector(NSResponder.cancelOperation(_:)) : #selector(NSResponder.insertNewline(_:)))
        await browser.commandWork?.value
        await browser.directoryReads.task?.value
        let folder = (escape ? suggested : "Papers") + "/"
        let grouped = [folder, folder + "a", folder + "b", "ab"].sorted()
        try #require(tree.snapshot() == grouped && fixture.history.entries.count == 1)
        #expect(fixture.owner.window?.firstResponder !== field)
        #expect(fixture.windows.alerts.isEmpty && fixture.windows.sheets.isEmpty)
        let undo = try #require(fixture.owner.window?.undoManager)
        try #require(undo.canUndo && undo.undoActionName == OperationLog.displayName(SelectionFolder.actionName))
        undo.undo()
        await FileOps.undoWork?.value
        #expect(tree.snapshot() == before && !undo.canUndo && undo.canRedo)
        undo.redo()
        await FileOps.undoWork?.value
        #expect(tree.snapshot() == grouped && fixture.history.entries.count == 1)
    }

    @Test func escapeKeepsTheGeneratedNameAndTheNextRenameIsIndependent() async throws {
        let tree = try TestTree("Project/keep", "Projectx/other")
        let fixture = try await BrowserSelectionFixture(tree.root)
        defer { fixture.windows.detach() }
        let browser = fixture.browser
        let name = try await start(fixture, picking: [tree.url("Project")])
        let field = try editor(in: fixture, showing: name)
        field.string = "ignored"
        let label = try #require(browser.inlineRename.field)
        _ = browser.control(label, textView: field, doCommandBy: #selector(NSResponder.cancelOperation(_:)))
        await browser.commandWork?.value
        #expect(tree.text(name + "/Project/keep") == "Project/keep")
        #expect(fixture.history.entries.map(\.kind) == [.group])
        browser.beginRename(tree.url(name))
        let next = try editor(in: fixture, showing: name)
        await finish(next, in: fixture, name: "Renamed")
        #expect(fixture.history.entries.map(\.name) == [SelectionFolder.actionName, "Rename"])
        #expect(tree.text("Renamed/Project/keep") == "Project/keep")
    }

    @Test(arguments: [BrowserViewMode.list, .columns])
    func childrenInAnExpandedRowOrDeeperColumnStayInTheirParent(_ mode: BrowserViewMode) async throws {
        let tree = try TestTree("a/Project/nested", "a/Projectx/keep", "Project/keep", "ab/Project/keep")
        let fixture = try await BrowserSelectionFixture(tree.root)
        defer { fixture.windows.detach() }
        let browser = fixture.browser, parent = tree.url("a")
        browser.setMode(mode, remember: false)
        let node = try #require(browser.node(for: parent))
        var child: ColumnPane?
        if mode == .list {
            browser.outlineView.expandItem(node)
            await browser.loading.loadChildren(of: node, showHidden: false, applications: .standard) { _ in }.value
        } else {
            child = try await openChildColumn(parent, in: browser)
        }
        let name = try await start(fixture, picking: [tree.url("a/Project")])
        if mode == .list {
            await browser.loading.loadChildren(of: node, showHidden: false, applications: .standard) { _ in }.value
        } else { await child?.directoryReads.task?.value }
        let field = try editor(in: fixture, showing: name)
        await finish(field, in: fixture, name: "Wrapped")
        await child?.directoryReads.task?.value
        if mode == .list {
            await browser.loading.loadChildren(of: node, showHidden: false, applications: .standard) { _ in }.value
        }
        #expect(tree.snapshot() == ["a/", "a/Wrapped/", "a/Wrapped/Project/", "a/Wrapped/Project/nested", "a/Projectx/",
                                    "a/Projectx/keep", "Project/", "Project/keep", "ab/", "ab/Project/", "ab/Project/keep"].sorted())
        #expect(browser.selectedURLs.map(\.fileViewKey) == [tree.url("a/Wrapped").fileViewKey])
        #expect(fixture.history.entries.count == 1)
    }

    enum SelectionChange: CaseIterable {
        case refreshDuringMove, refreshDuringNaming, chooseAnotherItemDuringMove, chooseAnotherItemDuringNaming
    }

    @Test(arguments: SelectionChange.allCases, [false, true])
    func columnRefreshKeepsTheFollowUpUntilTheUserChoosesSomethingElse(_ change: SelectionChange, deeper: Bool) async throws {
        try await checkRefresh(change, mode: .columns, deeper: deeper)
    }

    @Test(arguments: SelectionChange.allCases, [BrowserViewMode.list, .grid, .gallery])
    func refreshKeepsTheNewFolderUnlessTheUserChoosesSomethingElse(_ change: SelectionChange, mode: BrowserViewMode) async throws {
        try await checkRefresh(change, mode: mode, deeper: false)
    }

    enum GalleryChoice: CaseIterable {
        case automatic, reorder, selection, click, home

        var confirmsPreview: Bool {
            switch self {
            case .automatic, .reorder: false
            case .selection, .click, .home: true
            }
        }

        func apply(to browser: BrowserViewController, item: URL) {
            #expect(browser.selectedURLs.map(\.fileViewKey) == [item.fileViewKey])
            switch self {
            case .automatic: break
            case .reorder: browser.applySort(.name, ascending: false, remember: false)
            case .selection: browser.select([item])
            case .click: browser.gallery.noteClick(at: 0, extending: false)
            case .home: #expect(browser.gallery.strip.move(for: KeyCode.home, plain: true, extend: false))
            }
        }
    }

    @Test(arguments: GalleryChoice.allCases)
    func galleryMayAlreadyBePreviewingTheItemTheUserChooses(_ choice: GalleryChoice) async throws {
        let change: SelectionChange = choice.confirmsPreview ? .chooseAnotherItemDuringNaming : .refreshDuringNaming
        try await checkRefresh(change, mode: .gallery, deeper: false, preview: choice)
    }

    private func checkRefresh(_ change: SelectionChange, mode: BrowserViewMode, deeper: Bool, preview: GalleryChoice? = nil) async throws {
        let tree = try TestTree("a/Project/nested", "a/Projectx/keep", "Project/keep")
        let fixture = try await BrowserSelectionFixture(deeper ? tree.root : tree.url("a"))
        defer { fixture.windows.detach() }
        let browser = fixture.browser, history = fixture.history
        browser.setMode(mode, remember: false)
        let column = deeper ? try await openChildColumn(tree.url("a"), in: browser) : nil
        let other = tree.url("a/Projectx")
        let duringMove = change == .refreshDuringMove || change == .chooseAnotherItemDuringMove
        let explicit = change == .chooseAnotherItemDuringMove || change == .chooseAnotherItemDuringNaming
        // Both filesystem changes are visible before the browser gets the result. Deliver the
        // listing at that boundary, while History is notifying its observers.
        let refresh: @MainActor () -> Void = {
            guard let path = history.entries.first?.containers.first else { return }
            let folder = URL(filePath: path, directoryHint: .isDirectory)
            guard (folder.lastPathComponent != "Wrapped") == duringMove else { return }
            let entries = [other, folder].compactMap { FileEntry(url: $0) }
            if let preview {
                // A watcher has already dropped the old name. Projectx is first, before Wrapped.
                browser.apply(entries, preservingState: true)
                preview.apply(to: browser, item: other)
            } else if explicit { browser.select([other]) }
            if let column { column.setEntries(entries, matches: [:]) }
            else { browser.apply(entries, preservingState: true) }
        }
        let token = NotificationCenter.default.addObserver(forName: .operationLogChanged, object: history, queue: nil) { _ in
            MainActor.assumeIsolated { refresh() }
        }
        defer { NotificationCenter.default.removeObserver(token) }
        let name = try await start(fixture, picking: [tree.url("a/Project")])
        await column?.directoryReads.task?.value
        if change == .chooseAnotherItemDuringMove {
            #expect(!(fixture.owner.window?.firstResponder is NSTextView))
        } else {
            let field = try editor(in: fixture, showing: name)
            await finish(field, in: fixture, name: "Wrapped")
            await column?.directoryReads.task?.value
        }
        let final = change == .chooseAnotherItemDuringMove ? name : "Wrapped"
        #expect(browser.selectedURLs.map(\.fileViewKey) == [(explicit ? other : tree.url("a/" + final)).fileViewKey])
        #expect(tree.text("a/" + final + "/Project/nested") == "a/Project/nested")
        #expect(tree.text("a/Projectx/keep") == "a/Projectx/keep" && tree.text("Project/keep") == "Project/keep")
        #expect(history.entries.count == 1)
    }

    @Test func aNewExplicitSelectionCancelsOnlyTheWaitingEditor() async throws {
        let tree = try TestTree("a", "ab")
        let reads = ControlledDirectoryReads(), windows = RecordingWindows()
        let env = try IndependentEnvironment(directories: reads.reader, windows: windows.boundary)
        let window = try windows.open(tree.root, services: env.services)
        defer { windows.detach(); reads.stop() }
        let browser = window.browser
        let a = try #require(FileEntry(url: tree.url("a"))), ab = try #require(FileEntry(url: tree.url("ab")))
        try await reads.request(0).finish(.success([a, ab]))
        await browser.directoryReads.task?.value
        browser.select([a.url])
        browser.newFolderWithSelection(nil)
        await browser.commandWork?.value
        let url = try #require(browser.pending.rename?.url)
        let folder = try #require(FileEntry(url: url))
        let reading = try #require(browser.directoryReads.task)
        let listing = try await reads.request(for: tree.root)
        browser.select([ab.url])
        listing.finish(.success([folder, ab]))
        await reading.value
        #expect(browser.pending.rename == nil && !browser.inlineRename.isEditing)
        #expect(browser.selectedURLs.map(\.fileViewKey) == [ab.fileViewKey])
        #expect(tree.text(url.lastPathComponent + "/a") == "a")
    }

    @Test func filteringCannotHideTheNewEditorOrAddUnselectedItems() async throws {
        let tree = try TestTree("report.txt", "else", "reports.pdf")
        let fixture = try await BrowserSelectionFixture(tree.root)
        defer { fixture.windows.detach() }
        let browser = fixture.browser
        browser.setFilter("report")
        let name = try await start(fixture, picking: [tree.url("report.txt")])
        _ = try editor(in: fixture, showing: name)
        #expect(browser.filter.isEmpty)
        #expect(tree.snapshot() == [name + "/", name + "/report.txt", "else", "reports.pdf"].sorted())
    }

    @Test func shortcutPaletteAndMenuStayBoundToTheOriginalSelection() async throws {
        let tree = try TestTree("a", "ab")
        let before = tree.snapshot()
        let fixture = try await BrowserSelectionFixture(tree.root)
        defer { fixture.windows.detach() }
        let browser = fixture.browser, item = command.menuItem()
        #expect(item.keyEquivalent == "n" && item.keyEquivalentModifierMask == [.control, .command])
        #expect(command.id == "newFolderWithSelection:" && command.owner == .browser)
        #expect(!browser.validateMenuItem(item))
        browser.select([tree.url("a")])
        let menu = try fixture.selectionMenu()
        let stale = try #require(menu.items.first { $0.action == command.action })
        let palette = try #require(fixture.owner.commandItems().first { $0.commandID == command.id })
        browser.select([tree.url("ab")])
        #expect(!browser.validateMenuItem(stale))
        browser.newFolderWithSelection(stale)
        palette.run()
        await browser.commandWork?.value
        #expect(tree.snapshot() == before && fixture.history.entries.isEmpty)
        let current = try #require(fixture.owner.commandItems().first { $0.commandID == command.id })
        current.run()
        await browser.commandWork?.value
        await browser.directoryReads.task?.value
        #expect(fixture.history.entries.first?.moves.map(\.from) == [tree.url("ab").path])
    }

    @Test(arguments: [false, true])
    func aMenuCannotActOnTheNextOccupantOfTheSamePath(refreshed: Bool) async throws {
        let tree = try TestTree("a", "ab", "next")
        let fixture = try await BrowserSelectionFixture(tree.root)
        defer { fixture.windows.detach() }
        let browser = fixture.browser, selected = tree.url("a")
        browser.select([selected])
        let menu = try fixture.selectionMenu()
        let item = try #require(menu.items.first { $0.action == command.action })
        let palette = try #require(fixture.owner.commandItems().first { $0.commandID == command.id })
        let listed = try #require(browser.selectedEntries.first?.fileNumber)
        try FileManager.default.moveItem(at: selected, to: tree.url("first"))
        try FileManager.default.moveItem(at: tree.url("next"), to: selected)
        try #require(listed != FileIdentity.read(selected.path)?.inode)
        if refreshed {
            browser.refresh()
            await browser.directoryReads.task?.value
            browser.select([selected])
            #expect(!browser.validateMenuItem(item))
            palette.run()
        }
        let before = tree.snapshot()
        browser.newFolderWithSelection(item)
        await browser.commandWork?.value
        #expect(tree.snapshot() == before && tree.text("a") == "next" && fixture.history.entries.isEmpty)
    }

    @Test func noGroupingInResultsDiskUsageOrMixedParents() async throws {
        let tree = try TestTree("a/file", "ab/file", "one.txt")
        let before = tree.snapshot()
        let fixture = try await BrowserSelectionFixture(tree.root)
        defer { fixture.windows.detach() }
        let browser = fixture.browser
        func unavailable() async {
            #expect(!browser.validateMenuItem(command.menuItem()))
            #expect(!browser.contextMenu().items.contains { $0.action == command.action })
            #expect(!fixture.owner.commandItems().contains { $0.commandID == command.id })
            browser.newFolderWithSelection(nil)
            await browser.commandWork?.value
        }
        let selected = tree.url("a/file")
        let node = try #require(browser.node(for: tree.url("a")))
        browser.outlineView.expandItem(node)
        await browser.loading.loadChildren(of: node, showHidden: false, applications: .standard) { _ in }.value
        browser.select([selected, tree.url("one.txt")])
        try #require(browser.selectedURLs.count == 2)
        await unavailable()
        browser.setMode(.treemap, remember: false)
        browser.select([tree.url("one.txt")])
        await unavailable()
        let hit = try #require(FileEntry(url: selected))
        browser.showResults([hit], total: 1)
        browser.select([selected])
        await unavailable()
        #expect(tree.snapshot() == before && fixture.history.entries.isEmpty)
    }

    @Test(arguments: ["selection", "view", "navigation", "hide", "close", "replace"])
    func latePreparationNeverChangesAnAbandonedSelection(_ action: String) async throws {
        let tree = try TestTree("a", "ab")
        let before = tree.snapshot()
        let fixture = try await BrowserSelectionFixture(tree.root)
        defer { fixture.windows.detach() }
        let browser = fixture.browser, gate = PreviewReadGate<SiblingSelection>()
        browser.select([tree.url("a")])
        let entries = browser.selectedEntries
        let prepared = try await SiblingSelection.prepare(entries, copies: fixture.environment.services.copies)
        browser.localCommands.group(entries, prepare: { _, _ in try await gate.read() }) { _ in Issue.record("Stale name") }
        let work = try #require(browser.commandWork)
        await gate.waitUntilStarted()
        switch action {
        case "selection": browser.select([tree.url("ab")]); browser.select(entries.map(\.url))
        case "view": browser.setMode(.grid, remember: false)
        case "navigation": browser.noteNavigationContextChanged()
        case "hide": browser.tabWillHide()
        case "close": browser.stopBackgroundWork()
        default:
            browser.localCommands.group(entries, prepare: { _, _ in throw CancellationError() }) { _ in Issue.record("Unexpected name") }
        }
        #expect(work.isCancelled)
        gate.finish(.success(prepared))
        await work.value
        await browser.commandWork?.value
        #expect(tree.snapshot() == before && fixture.history.entries.isEmpty)
    }
}
