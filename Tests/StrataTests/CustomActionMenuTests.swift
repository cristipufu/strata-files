import AppKit
import Testing
@testable import Strata
@testable import StrataActions
@testable import StrataQueue
@testable import StrataFiles

@MainActor struct CustomActionMenuTests {
    @Test func nativeMenusKeepSavedOrderAndExistingCommandsAndOpenOnlyTheirOwnSettings() async throws {
        let tree = try TestTree("a.txt", "ab.pdf")
        var shown: [SettingID] = []
        let actions = [ActionFixtures.action("First", scope: .files, extensions: ["txt"]),
                       ActionFixtures.action("Hidden", enabled: false), ActionFixtures.action("Second"),
                       ActionFixtures.action("Folder", scope: .folders)]
        let owner = try await ActionBrowser(tree.root, actions: actions, showSetting: { shown.append($0) })
        defer { owner.close() }
        let browser = owner.browser
        browser.select([tree.url("a.txt")])
        let menu = browser.contextMenu()
        let child = try #require(owner.submenu(in: menu))
        let delegate = try #require(child.delegate as? CustomActionsMenu)
        delegate.menuNeedsUpdate(child)
        let commands = child.items.filter { $0.action == #selector(BrowserViewController.runCustomAction(_:)) }
        #expect(commands.map(\.title) == ["First…", "Second…"])
        #expect(!child.autoenablesItems)
        #expect(commands.allSatisfy { $0.target === browser && $0.isEnabled && browser.validateMenuItem($0) })
        let position = try #require(menu.items.firstIndex { $0.submenu === child })
        let rename = try #require(menu.items.firstIndex { $0.action == StrataCommand.renameSelection.action })
        #expect(position < rename)
        #expect(menu.items.contains { $0.representedObject is OpenWithMenu })
        #expect(menu.delegate != nil)
        let manage = try #require(child.items.last)
        #expect(manage.action == #selector(BrowserViewController.manageCustomActions(_:)))
        browser.manageCustomActions(manage)
        #expect(shown == [.customActions])
        browser.select([tree.url("a.txt"), tree.url("ab.pdf")])
        delegate.menuNeedsUpdate(child)
        #expect(commands.allSatisfy { !$0.isEnabled } && manage.isEnabled)
        #expect(owner.submenu(in: browser.contextMenu())?.items.first?.title == "Second…")
        #expect(!browser.validateMenuItem(try #require(commands.first)))
        let before = try #require(owner.store.available)
        try await owner.store.save([actions[0]], replacing: before)
        #expect(owner.submenu(in: browser.contextMenu()) == nil)
        #expect(await owner.recording.calls.isEmpty)
        #expect(tree.snapshot() == ["a.txt", "ab.pdf"])
    }

    @Test func everyViewKeepsTheWholeOrderedSelectionAndOnlyExplicitBackgroundClicksUseTheFolder() async throws {
        let tree = try TestTree("a.txt", "ab.txt", "b/", "b/item")
        let before = tree.snapshot()
        let owner = try await ActionBrowser(tree.root, actions: [ActionFixtures.action(background: true)])
        defer { owner.close() }
        let browser = owner.browser
        for mode in BrowserViewMode.ordered {
            browser.setMode(mode, remember: false)
            browser.select([tree.url("a.txt"), tree.url("ab.txt")])
            let expected = browser.selectedURLs.map(\.path)
            try #require(expected.count == 2, "\(mode)")
            let request = try #require(try owner.item().representedObject as? CustomActionRequest)
            #expect(request.origin.inputs.paths == expected, "\(mode)")
            #expect(!request.origin.inputs.background)
            #expect(owner.submenu(in: browser.makeContextMenu(background: true)) == nil)
            browser.select([])
            if browser.selectedURLs.isEmpty {
                #expect(owner.submenu(in: browser.contextMenu()) == nil)
                let menu = owner.submenu(in: browser.makeContextMenu(background: true))
                if mode == .treemap { #expect(menu == nil) }
                else {
                    let captured = try #require(menu?.items.first?.representedObject as? CustomActionRequest)
                    // A pane shortens /private/var to /var on entry. Keep the spelling the pane actually shows.
                    let loaded = try #require(browser.targetDirectory)
                    #expect(FilePathKey(loaded) == FilePathKey(tree.root))
                    #expect(captured.origin.inputs.paths == [loaded.path], "\(mode)")
                    #expect(captured.origin.inputs.background)
                    let checked = try await captured.origin.inputs.verify()
                    #expect(checked.first?.item == FileIdentity.read(tree.root.path))
                }
            }
        }
        browser.showResults([], total: 0)
        #expect(owner.submenu(in: browser.makeContextMenu(background: true)) == nil)
        #expect(tree.snapshot() == before)
    }

    @Test func aReusedIconOrThumbnailCannotSupplyAnItemOrTurnIntoAFolderClick() async throws {
        let tree = try TestTree("a.txt", "other.txt")
        let owner = try await ActionBrowser(tree.root, actions: [ActionFixtures.action(background: true)])
        defer { owner.close() }
        let browser = owner.browser
        let window = try #require(owner.controller.window)
        let path = IndexPath(item: 0, section: 0)
        browser.setMode(.grid, remember: false)
        browser.view.layoutSubtreeIfNeeded()
        let grid = try #require(browser.gridController)
        let icon = try #require(grid.collectionView.item(at: path) as? GridItem)
        let box = icon.itemView.iconBoxRect
        let point = grid.collectionView.convert(NSPoint(x: box.midX, y: box.midY), from: icon.itemView)
        let menu = try #require(grid.contextMenu(at: point))
        let command = try #require(owner.submenu(in: menu)?.items.first?.representedObject as? CustomActionRequest)
        #expect(!command.origin.inputs.background && command.origin.inputs.paths == browser.selectedURLs.map(\.path))
        icon.prepareForReuse()
        #expect(grid.contextMenu(at: point) == nil)

        browser.setMode(.gallery, remember: false)
        browser.view.layoutSubtreeIfNeeded()
        let strip = try #require(browser.galleryController?.strip)
        let item = try #require(strip.item(at: path) as? GalleryThumbnailItem)
        let center = NSPoint(x: item.view.bounds.midX, y: item.view.bounds.midY)
        let click = try #require(NSEvent.mouseEvent(with: .rightMouseDown,
            location: item.view.convert(center, to: nil), modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        let gallery = try #require(strip.menu(for: click))
        let choice = try #require(owner.submenu(in: gallery)?.items.first?.representedObject as? CustomActionRequest)
        #expect(!choice.origin.inputs.background && choice.origin.inputs.paths == browser.selectedURLs.map(\.path))
        item.prepareForReuse()
        #expect(strip.menu(for: click) == nil)
        #expect(owner.sheets.alerts.isEmpty && browser.actionSession.task == nil)
        #expect(await owner.recording.calls.isEmpty)
        #expect(tree.snapshot() == ["a.txt", "other.txt"])
    }

    @Test func anOldMenuCannotReviveAfterSwitchingViewsAndBackWithTheSameSelection() async throws {
        let tree = try TestTree("file.txt")
        let owner = try await ActionBrowser(tree.root, actions: [ActionFixtures.action(background: true)])
        defer { owner.close() }
        let browser = owner.browser
        for background in [true, false] {
            let paths = background ? [] : [tree.url("file.txt")]
            browser.select(paths)
            let item = try owner.item(background: background)
            try #require(browser.validateMenuItem(item))
            browser.setMode(.grid, remember: false)
            browser.setMode(.list, remember: false)
            #expect(browser.selectedURLs == paths)
            #expect(!browser.validateMenuItem(item))
            browser.runCustomAction(item)
            #expect(browser.actionSession.task == nil)
            #expect(browser.validateMenuItem(try owner.item(background: background)))
        }
        #expect(owner.sheets.alerts.isEmpty)
        #expect(await owner.recording.calls.isEmpty)
        #expect(tree.snapshot() == ["file.txt"])
    }

    @Test func aFailedListingCannotSupplyAnImplicitFolderOrAStaleViewMenu() async throws {
        let tree = try TestTree("a", "ab")
        let failed = DirectoryReader(read: { _, _, _ in throw CocoaError(.fileReadNoPermission) })
        let owner = try await ActionBrowser(tree.root, actions: [ActionFixtures.action(background: true)], directories: failed)
        defer { owner.close() }
        let browser = owner.browser
        try #require(browser.loadError != nil)
        #expect(owner.submenu(in: browser.makeContextMenu(background: true)) == nil)
        #expect(browser.contextMenu(for: browser.grid, background: true) == nil)
        #expect(await owner.recording.calls.isEmpty)
        #expect(tree.snapshot() == ["a", "ab"])
    }

    @Test func tooManySelectedPathsExplainTheLimitWithoutOfferingAnySubset() async throws {
        let tree = try TestTree("keep")
        let action = ActionFixtures.action()
        let owner = try await ActionBrowser(tree.root, actions: [action])
        defer { owner.close() }
        let browser = owner.browser
        let hits = (0...CustomAction.maximumItems).map { ActionFixtures.entry(tree.url("hit-\($0)"), listed: false) }
        browser.showResults(hits, total: hits.count)
        browser.select(hits.map(\.url))
        try #require(browser.selectedURLs.count == CustomAction.maximumItems + 1)
        #expect(!browser.canRunAction(action.id) && browser.selectedActionOrigin() == nil)
        let menu = browser.contextMenu()
        let child = try #require(menu.items.compactMap(\.submenu).first {
            $0.items.first?.title == ActionError.tooMany.localizedDescription
        })
        #expect(child.items.first?.isEnabled == false)
        #expect(!child.items.contains { $0.representedObject is CustomActionRequest })
        browser.select(hits.dropLast().map(\.url))
        #expect(browser.canRunAction(action.id))
        #expect(browser.selectedActionOrigin()?.inputs.paths.count == CustomAction.maximumItems)
        #expect(await owner.recording.calls.isEmpty)
        #expect(tree.snapshot() == ["keep"])
    }

    @Test func anExpandedRowAndADeeperColumnSupplyOnlyTheirActualItems() async throws {
        let tree = try TestTree("folder/child.txt", "folder/neighbour.txt", "child.txt")
        let before = tree.snapshot()
        let owner = try await ActionBrowser(tree.root, actions: [ActionFixtures.action(background: true)])
        defer { owner.close() }
        let browser = owner.browser
        let child = tree.url("folder/child.txt")
        let node = try #require(browser.node(for: tree.url("folder")))
        browser.outlineView.expandItem(node)
        for _ in 0..<200 where browser.node(for: child) == nil { try await Task.sleep(for: .milliseconds(20)) }
        browser.select([child])
        let expanded = try #require(try owner.item().representedObject as? CustomActionRequest)
        #expect(expanded.origin.inputs.paths == [child.path])
        browser.select([tree.url("folder"), child])
        let nested = try #require(try owner.item().representedObject as? CustomActionRequest)
        #expect(nested.origin.inputs.paths == [tree.url("folder").path, child.path])
        browser.setMode(.columns, remember: false)
        let columns = browser.columns
        columns.select([tree.url("folder")], scroll: false)
        let pane = try #require(columnPanes(in: columns.view).first { !$0.isRoot })
        await pane.directoryReads.task?.value
        try #require(pane.isLoaded)
        let index = try #require((0..<pane.tableView.numberOfRows).first { pane.entry(at: $0)?.url.path == child.path })
        pane.tableView.selectRowIndexes([index], byExtendingSelection: false)
        let menu = try #require(pane.contextMenu(background: false))
        let selected = try #require(owner.submenu(in: menu)?.items.first?.representedObject as? CustomActionRequest)
        #expect(selected.origin.inputs.paths == [child.path])
        pane.tableView.deselectAll(nil)
        let background = try #require(pane.contextMenu(background: true))
        let capture = try #require(owner.submenu(in: background)?.items.first?.representedObject as? CustomActionRequest)
        #expect(capture.origin.inputs.paths == [pane.folder.path])
        #expect(capture.origin.inputs.background)
        #expect(tree.snapshot() == before)
    }

    private func columnPanes(in view: NSView) -> [ColumnPane] {
        view.subviews.flatMap { child in (child as? ColumnPane).map { [$0] } ?? columnPanes(in: child) }
    }

    @Test func aRightClickInTheOtherPaneKeepsItsOwnSelectionAfterFocusMoves() async throws {
        let tree = try TestTree("left/a", "right/a", "right/ab", "right/b")
        let before = tree.snapshot()
        let owner = try await ActionBrowser(tree.url("left"), other: tree.url("right"))
        defer { owner.close() }
        let window = try #require(owner.controller.window)
        let first = owner.browser, other = try #require(owner.controller.otherBrowser)
        first.select([tree.url("left/a")])
        other.select([tree.url("right/a"), tree.url("right/ab")])
        let outline = other.outlineView
        func click(_ path: String) throws -> NSMenuItem {
            let node = try #require(other.node(for: tree.url(path)))
            let row = outline.rect(ofRow: outline.row(forItem: node))
            let event = try #require(NSEvent.mouseEvent(with: .rightMouseDown,
                location: outline.convert(NSPoint(x: row.midX, y: row.midY), to: nil), modifierFlags: [],
                timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            let menu = try #require(outline.menu(for: event))
            return try #require(owner.submenu(in: menu)?.items.first)
        }
        let both = try click("right/ab")
        #expect(other.selectedURLs.count == 2)
        let one = try click("right/b")
        #expect(other.selectedURLs.map(\.path) == [tree.url("right/b").path])
        #expect(!other.validateMenuItem(both))
        #expect(!first.validateMenuItem(one))
        other.runCustomAction(one)
        await other.actionSession.task?.value
        let reply = try #require(owner.sheets.replies.last)
        try #require(window.makeFirstResponder(first.focusView))
        reply(.alertFirstButtonReturn)
        await other.actionSession.task?.value
        await owner.settle()
        let calls = await owner.recording.calls
        #expect(calls.map(\.arguments) == [[tree.url("right/b").path]])
        #expect(first.selectedURLs.map(\.path) == [tree.url("left/a").path])
        #expect(tree.snapshot() == before)
    }

    @Test func editingTheCatalogImmediatelyInvalidatesOpenCommandsAndAnUnlistedLookup() async throws {
        let tree = try TestTree("chosen", "other")
        let owner = try await ActionBrowser(tree.root)
        defer { owner.close() }
        let browser = owner.browser
        let chosen = tree.url("chosen")
        let catalog = try #require(owner.store.available)

        func openSubmenu() throws -> (NSMenu, CustomActionsMenu) {
            browser.select([chosen])
            let item = try #require(browser.contextMenu().items.first { $0.representedObject is CustomActionsMenu })
            let submenu = try #require(item.submenu), delegate = try #require(item.representedObject as? CustomActionsMenu)
            delegate.menuNeedsUpdate(submenu)
            return (submenu, delegate)
        }

        let (listed, visible) = try openSubmenu()
        let command = try #require(listed.items.first)
        try #require(command.isEnabled)
        owner.store.apply(catalog.actions, replacing: catalog)
        #expect(!command.isEnabled)
        visible.menuDidClose(listed)
        await owner.store.update?.value
        let updated = try #require(owner.store.available)
        browser.showResults([ActionFixtures.entry(chosen, listed: false)], total: 1)
        let (menu, looking) = try openSubmenu()
        let lookup = try #require(looking.loading)
        owner.store.apply([], replacing: updated)
        #expect(lookup.isCancelled && looking.loading == nil)
        await lookup.value
        await owner.store.update?.value
        #expect(!menu.items.contains { $0.representedObject is CustomActionRequest })
        browser.runCustomAction(command)
        #expect(owner.sheets.alerts.isEmpty && browser.actionSession.task == nil)
        #expect(await owner.recording.calls.isEmpty)
        #expect(tree.snapshot() == ["chosen", "other"])
    }

    @Test func aResolvedSearchResultCannotPassItsReplacementToAnAction() async throws {
        let tree = try TestTree("first/a", "first/ab", "second/a")
        let owner = try await ActionBrowser(tree.root)
        defer { owner.close() }
        owner.environment.preferences.confirmCustomActions = false
        let browser = owner.browser, chosen = tree.url("first/a")
        browser.showResults([ActionFixtures.entry(chosen, listed: false)], total: 1)
        browser.select([chosen])
        let item = try #require(browser.contextMenu().items.first { $0.representedObject is CustomActionsMenu })
        let submenu = try #require(item.submenu), delegate = try #require(item.representedObject as? CustomActionsMenu)
        delegate.menuNeedsUpdate(submenu)
        await delegate.loading?.value
        let command = try #require(submenu.items.first { $0.representedObject is CustomActionRequest })
        try FileManager.default.moveItem(at: chosen, to: tree.url("original"))
        try tree.add(["first/a"])
        let replaced = tree.snapshot()
        browser.runCustomAction(command)
        await owner.settle()
        #expect(await owner.recording.calls.isEmpty)
        #expect(owner.environment.services.transfers.jobs.isEmpty)
        #expect(tree.snapshot() == replaced)
    }

    @Test func unlistedResultsWaitForTheSubmenuAndRejectLinksAndClosedLookups() async throws {
        let tree = try TestTree("first/a", "second/a", "link -> first/a")
        let before = tree.snapshot()
        let owner = try await ActionBrowser(tree.root)
        defer { owner.close() }
        let browser = owner.browser
        func lookup(_ names: [String]) throws -> (NSMenu, CustomActionsMenu) {
            let urls = names.map(tree.url)
            browser.showResults(urls.map { ActionFixtures.entry($0, listed: false) }, total: names.count)
            browser.select(urls)
            let item = try #require(browser.contextMenu().items.first { $0.representedObject is CustomActionsMenu })
            let submenu = try #require(item.submenu), delegate = try #require(item.representedObject as? CustomActionsMenu)
            #expect(submenu.items.first?.action == nil)
            delegate.menuNeedsUpdate(submenu)
            return (submenu, delegate)
        }
        let (menu, delegate) = try lookup(["first/a", "second/a"])
        let first = delegate.loading
        delegate.menuDidClose(menu)
        await first?.value
        #expect(menu.items.first?.action == nil)
        delegate.menuNeedsUpdate(menu)
        await delegate.loading?.value
        let request = try #require(menu.items.first?.representedObject as? CustomActionRequest)
        #expect(request.origin.inputs.paths == browser.selectedURLs.map(\.path))
        #expect(request.origin.inputs.paths.count == 2)
        let (bad, later) = try lookup(["first/a", "link"])
        await later.loading?.value
        #expect(!bad.items.contains { $0.representedObject is CustomActionRequest })
        let (stale, closing) = try lookup(["first/a"])
        let held = try #require(closing.loading)
        browser.stopBackgroundWork()
        #expect(held.isCancelled && closing.loading == nil)
        await held.value
        #expect(!stale.items.contains { $0.representedObject is CustomActionRequest })
        #expect(await owner.recording.calls.isEmpty)
        #expect(tree.snapshot() == before)
    }
}
