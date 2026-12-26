import AppKit
import Testing
@testable import Strata
@testable import StrataAI
@testable import StrataConnections
@testable import StrataDev
@testable import StrataFiles
@testable import StrataQueue
@testable import StrataModel
@testable import StrataSearch

@Suite(.serialized)
struct CommandCatalogTests {
    let testEnvironment: IndependentEnvironment

    init() throws { testEnvironment = try IndependentEnvironment() }

    private func waitForLoad(_ browser: BrowserViewController) async throws {
        for _ in 0..<200 {
            if browser.isLoaded && !browser.isLoadingFolder { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(browser.isLoaded && !browser.isLoadingFolder)
    }

    private func window(at folder: URL, other: URL? = nil) throws -> BrowserWindowController {
        let _ = NSApplication.shared
        let controller = BrowserWindowController(location: folder, secondPane: other, services: testEnvironment.services)
        controller.split.splitView.autosaveName = nil
        let window = try #require(controller.window)
        window.setFrameAutosaveName("")
        return controller
    }

    private func offered(_ command: StrataCommand, by controller: BrowserWindowController) -> Bool {
        controller.commandItems().contains { $0.commandID == command.id }
    }

    @Test func paletteAndContextMenuUseNativeAvailabilityInEveryViewAndBothPanes() async throws {
        let tree = try TestTree("left/", "left/a.zip", "right/", "right/b.zip")
        let controller = try window(at: tree.url("left"), other: tree.url("right"))
        defer { controller.window?.contentViewController = nil }
        let first = controller.browser
        let second = try #require(controller.otherBrowser)
        try await waitForLoad(first)
        try await waitForLoad(second)
        for (browser, selected) in [(first, tree.url("left/a.zip")), (second, tree.url("right/b.zip"))] {
            for mode in BrowserViewMode.ordered {
                browser.setMode(mode, remember: false)
                controller.window?.makeFirstResponder(browser.focusView)
                try #require(controller.browser === browser)
                browser.select([selected])
                try #require(browser.selectedURLs == [selected])
                let context = browser.contextMenu()
                let canGroup = [.list, .grid, .columns].contains(mode)
                #expect(offered(.groupBy(.fileExtension), by: controller) == canGroup)
                for command in [StrataCommand.duplicate, .renameSelection, .newFolder, .compress, .compressWithOptions, .extract, .share, .moveToTrash] {
                    let native = command.menuItem()
                    let available = browser.validateMenuItem(native)
                    #expect(offered(command, by: controller) == available, "\(command.id) in \(mode)")
                    if let item = context.items.first(where: { $0.action == command.action }) {
                        #expect(item.identifier?.rawValue == command.id)
                        #expect(browser.validateMenuItem(item) == available)
                    }
                }
                #expect(offered(.renameSelection, by: controller) == (mode != .treemap))
                #expect(offered(.newFolder, by: controller) == (mode != .treemap))
                #expect(offered(.duplicate, by: controller))
            }
        }
        #expect(controller.window?.isVisible == false)
        #expect(tree.snapshot() == ["left/", "left/a.zip", "right/", "right/b.zip"])
    }

    @Test func extensionGroupingFromThePaletteBelongsToTheCapturedPaneAndFolder() async throws {
        let tree = try TestTree("left/a.ARW", "left/a.jpg", "right/b.ARW")
        let before = tree.snapshot()
        let controller = try window(at: tree.url("left"), other: tree.url("right"))
        defer { controller.window?.contentViewController = nil }
        let left = controller.browser
        let right = try #require(controller.otherBrowser)
        await left.directoryReads.task?.value
        await right.directoryReads.task?.value
        let command = StrataCommand.groupBy(.fileExtension)
        let captured = try #require(controller.paletteCommand(command))
        controller.window?.makeFirstResponder(right.focusView)
        try #require(controller.browser === right)
        captured.run()
        #expect(left.grouping == .none && right.grouping == .none)
        try #require(controller.commandItems().first { $0.commandID == command.id }).run()
        #expect(left.grouping == .none && right.grouping == .fileExtension)
        right.showResults([try #require(FileEntry(url: tree.url("right/b.ARW")))], total: 1)
        #expect(!offered(command, by: controller))
        #expect(right.listGrouping == .none)
        #expect(tree.snapshot() == before)
    }

    @Test func commandsCapturedBeforeResultsOrNavigationRevalidateBeforeChangingFiles() async throws {
        let tree = try TestTree("a.zip", "next/", "next/b.zip")
        let controller = try window(at: tree.root)
        defer { controller.window?.contentViewController = nil }
        try await waitForLoad(controller.browser)
        controller.browser.setMode(.list, remember: false)
        let newFolder = try #require(controller.paletteCommand(.newFolder))
        let newFile = try #require(controller.paletteCommand(.newFile))
        controller.browser.showResults([try #require(FileEntry(url: tree.url("a.zip")))], total: 1)
        #expect(!offered(.newFolder, by: controller))
        #expect(!offered(.newFile, by: controller))
        newFolder.run()
        newFile.run()
        #expect(tree.snapshot() == ["a.zip", "next/", "next/b.zip"])
        controller.navigate(to: tree.url("next"))
        try #require(controller.browser.isLoadingFolder)
        #expect(!offered(.newFolder, by: controller))
        newFolder.run()
        newFile.run()
        try await waitForLoad(controller.browser)
        #expect(offered(.newFolder, by: controller))
        newFolder.run()
        newFile.run()
        #expect(controller.window?.isVisible == false)
        #expect(tree.snapshot() == ["a.zip", "next/", "next/b.zip"])
    }

    @Test func aCapturedCommandRechecksAvailabilityWithoutASelectionOrLocationChange() async throws {
        let tree = try TestTree("a.zip", "b.zip")
        let controller = try window(at: tree.root)
        defer { controller.window?.contentViewController = nil }
        try await waitForLoad(controller.browser)
        controller.browser.setMode(.list, remember: false)
        controller.browser.select([])
        let command = try #require(controller.paletteCommand(.newFolder))
        let window = try #require(controller.window)
        let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 120, height: 24))
        try #require(window.contentView).addSubview(editor)
        try #require(window.makeFirstResponder(editor))
        try #require(controller.browser.isEditingText)
        try #require(!offered(.newFolder, by: controller))
        try #require(controller.browser.selectedURLs.isEmpty)
        command.run()
        #expect(tree.snapshot() == ["a.zip", "b.zip"])
    }

    @Test func trashDoesNotOfferDuplicateAndKeepsPutBackTitle() async throws {
        let volume = try await ScratchVolume.make()
        do {
            let trash = volume.url(".Trashes/\(getuid())")
            try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
            let file = trash.appending(path: "a.txt")
            try Data("chosen".utf8).write(to: file)
            let controller = try window(at: trash)
            defer { controller.window?.contentViewController = nil }
            try await waitForLoad(controller.browser)
            controller.browser.setMode(.list, remember: false)
            controller.browser.select([file])
            try #require(controller.browser.isShowingTrash)
            try #require(controller.browser.selectedURLs.map(\.standardizedFileURL) == [file.standardizedFileURL])
            #expect(!offered(.duplicate, by: controller))
            #expect(!offered(.newFolder, by: controller))
            #expect(!controller.browser.validateMenuItem(StrataCommand.duplicate.menuItem()))
            let putBack = try #require(controller.paletteCommand(.moveToTrash))
            #expect(putBack.title == String(localized: "Put Back"))
            #expect(putBack.commandID == StrataCommand.moveToTrash.id)
            #expect(TestTree.listing(of: trash) == ["a.txt"])
            #expect(try Data(contentsOf: file) == Data("chosen".utf8))
        } catch {
            await volume.eject()
            throw error
        }
        await volume.eject()
    }

    @Test func archiveAvailabilityDoesNotDependOnDisplayText() async throws {
        let top = ArchiveCache.root.appending(path: "commands-\(UUID().uuidString)")
        let folder = top.appending(path: "contents")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: top) }
        let file = folder.appending(path: "a.txt")
        try Data("archive".utf8).write(to: file)
        let controller = try window(at: folder)
        defer { controller.window?.contentViewController = nil }
        try await waitForLoad(controller.browser)
        controller.browser.setMode(.list, remember: false)
        controller.browser.select([file])
        try #require(controller.browser.isInsideArchive)
        try #require(controller.browser.selectedURLs.map(\.standardizedFileURL) == [file.standardizedFileURL])
        #expect(controller.paletteCommand(.askStrata) == nil)
        for command in [StrataCommand.duplicate, .newFolder, .newFile, .renameSelection, .moveToTrash, .deleteImmediately, .editTags,
                        .compress, .compressWithOptions] {
            #expect(controller.paletteCommand(command, title: "Unrelated translated display text") == nil)
            #expect(!offered(command, by: controller))
        }
        let copy = try #require(controller.paletteCommand(.copyPath, title: "Same title as another command"))
        #expect(copy.commandID == StrataCommand.copyPath.id)
        #expect(copy.title == "Same title as another command")
        #expect(TestTree.listing(of: top) == ["contents/", "contents/a.txt"])
    }

    @Test func nativeDispatchStillRunsTheSelectedCommand() async throws {
        let tree = try TestTree("a.zip", "b.zip")
        let controller = try window(at: tree.root)
        defer { controller.window?.contentViewController = nil }
        try await waitForLoad(controller.browser)
        controller.browser.setMode(.list, remember: false)
        controller.browser.select([tree.url("a.zip")])
        let rename = try #require(controller.paletteCommand(.renameSelection, title: "A different title"))
        rename.run()
        let outline = controller.browser.outlineView
        let column = outline.column(withIdentifier: NSUserInterfaceItemIdentifier("name"))
        let cell = try #require(outline.view(atColumn: column, row: outline.selectedRow, makeIfNecessary: true) as? NSTableCellView)
        #expect(cell.textField?.isEditable == true)
        controller.window?.endEditing(for: nil)
        #expect(tree.snapshot() == ["a.zip", "b.zip"])
    }

    @Test func dockMenusAndDockSearchUseTheSameNativeCommandIdentities() {
        let _ = NSApplication.shared
        let dock = DockMenu(favorites: { [] }, newWindow: {}, recents: {}, openFolder: { _ in })
        let menu = dock.build()
        let definitions: [StrataCommand] = [.newWindow, .goRecents]
        for (item, command) in zip(menu.items, definitions) {
            #expect(item.identifier?.rawValue == command.id)
            #expect(item.title == command.title)
        }
        let shortcuts = testEnvironment.services.shortcuts
        let commands = DockSearchItems.commands(shortcuts: shortcuts)
        for command in [StrataCommand.newWindow, .goRecents, .showSettings, .toggleShelf, .emptyTrash, .connectToServer, .showShortcuts] {
            let item = commands.first { $0.commandID == command.id }
            #expect(item?.title == command.title)
            #expect(item?.shortcut == command.shortcut(in: shortcuts))
        }
        #expect(Set(commands.compactMap(\.commandID)).count == commands.count)
        #expect(dock.build().items.count == 2)
    }

    @Test func shortcutOverridesAndAlternatesKeepTheirExistingIdentities() throws {
        let app = NSApplication.shared
        let saved = (app.windowsMenu, app.helpMenu, app.servicesMenu)
        defer {
            app.windowsMenu = saved.0
            app.helpMenu = saved.1
            app.servicesMenu = saved.2
        }
        let menu = MainMenu.build()
        let fileActions = [StrataCommand.copy.action, StrataCommand.newFolder.action, StrataCommand.moveToTrash.action]
        let fileCommands = menu.items.flatMap { $0.submenu?.items ?? [] }
            .filter { item in item.action.map { fileActions.contains($0) } == true }
        #expect(fileCommands.count == 3)
        #expect(fileCommands.allSatisfy { $0.target == nil })
        let shortcuts = testEnvironment.services.shortcuts
        shortcuts.install(menu)
        let ids = shortcuts.commands.map(\.id)
        #expect(Set(ids).count == ids.count)
        #expect(ids.contains("go.openSelection"))
        #expect(ids.contains("go.editLocation"))
        for mode in BrowserViewMode.ordered { #expect(ids.contains(StrataCommand.view(mode).id)) }
        #expect(shortcuts.combo(for: "duplicate:").display == "⌘D")
        #expect(shortcuts.combo(for: "go.editLocation").display == "⌘L")
        shortcuts.overrides = ["moveToTrash:": .init(key: "d", modifiers: NSEvent.ModifierFlags.control.rawValue)]
        #expect(shortcuts.display(for: "moveToTrash:", fallback: .cleared) == "⌃D")
        #expect(shortcuts.display(for: "deleteImmediately:", fallback: .cleared) == "⌃⌥D")
        shortcuts.overrides = ["biggerIcons:": .init(key: "b", modifiers: NSEvent.ModifierFlags.command.rawValue)]
        #expect(shortcuts.display(for: "biggerIcons:", fallback: .cleared) == "⌘B")
        #expect(shortcuts.display(for: "biggerIcons:~1", fallback: .cleared) == "")
        // A second install must preserve the original defaults and the user's choices.
        shortcuts.install(menu)
        #expect(shortcuts.combo(for: "biggerIcons:").display == "⌘B")
        #expect(shortcuts.display(for: "biggerIcons:~1", fallback: .cleared) == "")
    }

    /// Builds the main menu and hands it to `body`, putting back the application's own menus afterwards.
    private func withMainMenu(_ body: (NSMenu) throws -> Void) rethrows {
        let app = NSApplication.shared
        let saved = (app.windowsMenu, app.helpMenu, app.servicesMenu)
        defer {
            app.windowsMenu = saved.0
            app.helpMenu = saved.1
            app.servicesMenu = saved.2
        }
        try body(MainMenu.build())
    }

    private func items(in menu: NSMenu) -> [NSMenuItem] {
        menu.items.flatMap { item in item.submenu.map { items(in: $0) } ?? [item] }
    }

    private func item(_ id: String, in menu: NSMenu) -> NSMenuItem? {
        items(in: menu).first { $0.identifier?.rawValue == id }
    }

    /// The keys on the menu item named `id`; nil when there's no such item.
    private func keys(_ id: String, in menu: NSMenu) -> String? {
        item(id, in: menu).map(keys)
    }

    private func keys(_ item: NSMenuItem) -> String {
        ShortcutStore.Combo(key: item.keyEquivalent, modifiers: item.keyEquivalentModifierMask.rawValue).display
    }

    @Test func tabCommandsHaveTheirOwnIdentitiesAndShortcuts() {
        withMainMenu { menu in
            let shortcuts = testEnvironment.services.shortcuts
            shortcuts.install(menu)
            let ids = shortcuts.commands.map(\.id)
            for id in ["closeBrowserWindow:", "showNextPaneTab:", "showPreviousPaneTab:", "moveTabToOtherPane:", "performClose:"] {
                #expect(ids.contains(id), "\(id)")
            }
            #expect(!ids.contains("showNextPaneTab:~1") && !ids.contains("showPreviousPaneTab:~1"), "Aliases aren't listed.")
            #expect(keys("performClose:", in: menu) == "⌘W")
            #expect(keys("closeBrowserWindow:", in: menu) == "⇧⌘W")
            #expect(keys("showNextPaneTab:", in: menu) == "⇧⌘]")
            #expect(keys("showPreviousPaneTab:", in: menu) == "⇧⌘[")
            #expect(keys("showNextPaneTab:~1", in: menu) == "⌃⇥")
            #expect(keys("showPreviousPaneTab:~1", in: menu) == "⌃⇧⇥")
            #expect(keys("moveTabToOtherPane:", in: menu) == "")
            #expect(item("showNextPaneTab:~1", in: menu)?.isHidden == true && item("closeBrowserWindow:", in: menu)?.isHidden == false)

            // The hidden aliases follow their command: quiet once it has keys of your choosing.
            shortcuts.overrides = ["showNextPaneTab:": .init(key: "n", modifiers: NSEvent.ModifierFlags([.command, .control]).rawValue)]
            #expect(keys("showNextPaneTab:", in: menu) == "⌃⌘N")
            #expect(keys("showNextPaneTab:~1", in: menu) == "")
            #expect(keys("showPreviousPaneTab:~1", in: menu) == "⌃⇧⇥")
            shortcuts.resetAll()
            #expect(keys("showNextPaneTab:~1", in: menu) == "⌃⇥")
        }
    }

    @Test(arguments: BrowserViewMode.allCases)
    func openInOtherPaneUsesOnlyTheTabOnShow(_ mode: BrowserViewMode) async throws {
        let tree = try TestTree("left/chosen/file", "right/", "background/")
        let before = tree.snapshot()
        let controller = try window(at: tree.url("left"), other: tree.url("background"))
        defer { controller.close() }
        let left = controller.pane, background = controller.panes[1]
        let right = try #require(controller.openPaneTab(at: tree.url("right"), inSide: 1))
        for pane in controller.allPanes { await pane.browser.directoryReads.task?.value }
        let previous = right.destination, chosen = tree.url("left/chosen")
        left.browser.setMode(mode, remember: false)
        try #require(controller.focusTab(left))
        left.browser.select([chosen])
        let command = StrataCommand.openInOtherPane
        let context = try #require(item(command.id, in: left.browser.contextMenu()))
        #expect(controller.validateMenuItem(command.menuItem()) && offered(command, by: controller))
        #expect(context.target === controller && controller.validateMenuItem(context))
        #expect(NSApp.sendAction(command.action, to: context.target, from: context))
        await right.browser.directoryReads.task?.value

        #expect(controller.pane === left && left.browser.selectedURLs.map(\.path) == [chosen.path])
        #expect((controller.window?.firstResponder as? NSView)?.isDescendant(of: left.host.view) == true)
        #expect(left.location.lastPathComponent == "left" && left.history.back.isEmpty)
        #expect(controller.panes[1] === right && controller.allPanes.count == 3)
        #expect(background.location.lastPathComponent == "background" && background.history.back.isEmpty)
        #expect(right.location.path == PathSpelling.short(chosen))
        #expect(right.browser.nodes.map(\.entry.name) == ["file"])
        #expect(right.history.back == [previous])
        #expect(tree.snapshot() == before)
    }

    @Test func openInOtherPaneShortcutWorksFromTheRightWithoutPaneTabs() async throws {
        let tree = try TestTree("left/", "right/inner/chosen/")
        testEnvironment.preferences.tabsInPanes = false
        let controller = try window(at: tree.url("left"), other: tree.url("right"))
        defer { controller.close() }
        let left = controller.panes[0], right = controller.panes[1]
        for pane in controller.panes { await pane.browser.directoryReads.task?.value }
        right.browser.setMode(.columns, remember: false)
        try #require(controller.focusTab(right))
        right.browser.select([tree.url("right/inner")])
        let scroll = try #require(right.browser.columns.view as? NSScrollView)
        let child = try #require(scroll.documentView?.subviews.compactMap { $0 as? ColumnPane }.first { !$0.isRoot })
        await child.directoryReads.task?.value
        let chosen = tree.url("right/inner/chosen")
        right.browser.select([chosen])
        try withMainMenu { menu in
            testEnvironment.services.shortcuts.install(menu)
            let entry = try #require(item(StrataCommand.openInOtherPane.id, in: menu))
            #expect(entry.target == nil && keys(entry) == "⌥⌘O")
            #expect(items(in: menu).filter { keys($0) == "⌥⌘O" }.count == 1)
            entry.target = controller
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .option],
                timestamp: 0, windowNumber: controller.window?.windowNumber ?? 0, context: nil,
                characters: "ø", charactersIgnoringModifiers: "o", isARepeat: false, keyCode: 31))
            #expect(menu.performKeyEquivalent(with: event))
        }
        #expect(controller.pane === right && controller.allPanes.count == 2)
        #expect(left.location.path == PathSpelling.short(chosen))
    }

    @Test func openInOtherPaneNeedsTwoPanesAndExactlyOneFolder() async throws {
        let tree = try TestTree("left/a/", "left/b/", "left/Tool.app/Contents/", "left/file", "right/")
        let controller = try window(at: tree.url("left"), other: tree.url("right"))
        defer { controller.close() }
        for pane in controller.panes { await pane.browser.directoryReads.task?.value }
        let source = controller.browser, right = controller.panes[1]
        source.setMode(.list, remember: false)
        func checkUnavailable(_ paths: [String]) throws {
            source.select(paths.map(tree.url))
            try #require(source.selectedURLs.count == paths.count)
            let command = StrataCommand.openInOtherPane
            #expect(!controller.validateMenuItem(command.menuItem()) && !offered(command, by: controller))
            #expect(item(command.id, in: source.contextMenu()) == nil)
            controller.openInOtherPane(nil)
            #expect(right.history.back.isEmpty && right.location.lastPathComponent == "right")
        }
        for paths in [[], ["left/file"], ["left/Tool.app"], ["left/a", "left/b"]] { try checkUnavailable(paths) }
        controller.toggleDualPane(nil)
        try checkUnavailable(["left/a"])
        #expect(!controller.isDualPane && controller.allPanes.count == 1)
    }

    @Test func openInOtherPaneRechecksBothTabsAndTheSourceSelection() async throws {
        let tree = try TestTree("left/a/", "left/b/", "right/", "next/")
        let controller = try window(at: tree.url("left"), other: tree.url("right"))
        defer { controller.close() }
        for pane in controller.panes { await pane.browser.directoryReads.task?.value }
        let left = controller.pane, right = controller.panes[1], command = StrataCommand.openInOtherPane
        let chosen = tree.url("left/a")
        left.browser.setMode(.list, remember: false)
        left.browser.select([chosen])
        func capture() throws -> () -> Void {
            let context = try #require(item(command.id, in: left.browser.contextMenu()))
            let palette = try #require(controller.paletteCommand(command))
            return {
                #expect(!controller.validateMenuItem(context))
                controller.openInOtherPane(context)
                palette.run()
                #expect(right.history.back.isEmpty && left.history.back.isEmpty)
            }
        }
        let selection = try capture()
        left.browser.select([tree.url("left/b")])
        selection()
        let location = try capture()
        controller.navigate(to: tree.url("next"), recordHistory: false)
        #expect(!controller.validateMenuItem(command.menuItem()))
        controller.navigate(to: tree.url("left"), select: tree.url("left/b"), recordHistory: false)
        await left.browser.directoryReads.task?.value
        location()
        let view = try capture()
        left.browser.setMode(.grid, remember: false)
        view()
        left.browser.select([chosen])
        let folder = try capture()
        left.browser.showResults([try #require(FileEntry(url: chosen))], total: 1)
        left.browser.select([chosen])
        folder()
        let tab = try capture()
        let next = try #require(controller.openPaneTab(at: tree.url("next"), inSide: 1))
        try #require(controller.focusTab(left))
        tab()
        #expect(next.location.lastPathComponent == "next" && next.history.back.isEmpty)
        try #require(controller.commandItems().first { $0.commandID == command.id }).run()
        #expect(next.location.path == PathSpelling.short(chosen))
        #expect(controller.pane === left && left.browser.isShowingResults)
    }

    @Test func swapPanesTakesKeysNoOtherCommandHas() throws {
        withMainMenu { menu in
            let shortcuts = testEnvironment.services.shortcuts
            shortcuts.install(menu)
            #expect(keys("swapPanes:", in: menu) == "⌃⌘\\")
            #expect(items(in: menu).filter { keys($0) == "⌃⌘\\" }.count == 1)
            #expect(shortcuts.commands.contains { $0.id == "swapPanes:" })
        }
    }

    @Test func backslashDispatchesTheThreePaneCommandsIndependently() throws {
        let tree = try TestTree("left/a", "right/b")
        let before = tree.snapshot()
        let controller = try window(at: tree.url("left"), other: tree.url("right"))
        defer { controller.close() }
        let original = controller.panes
        try #require(controller.focusTab(original[0]))
        try withMainMenu { menu in
            testEnvironment.services.shortcuts.install(menu)
            for command in [StrataCommand.toggleDualPane, .focusOtherPane, .swapPanes] {
                let entry = try #require(item(command.id, in: menu))
                #expect(entry.target == nil)
                // An unshown window is outside the key-window responder chain.
                entry.target = controller
            }
            func press(_ flags: NSEvent.ModifierFlags) throws -> Bool {
                // Control-backslash sends U+001C but still has backslash as its unmodified key.
                let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                    timestamp: 0, windowNumber: controller.window?.windowNumber ?? 0, context: nil,
                    characters: flags.contains(.control) ? "\u{1C}" : "\\", charactersIgnoringModifiers: "\\",
                    isARepeat: false, keyCode: 42))
                return menu.performKeyEquivalent(with: event)
            }
            #expect(try press([.command, .control]))
            #expect(controller.panes.first === original[1] && controller.pane === original[0])
            #expect(try press([.command, .option]))
            #expect(controller.panes.first === original[1] && controller.pane === original[1])
            #expect(try press(.command))
            #expect(!controller.isDualPane && controller.pane === original[1])
        }
        #expect(tree.snapshot() == before)
    }

    @Test func aSavedShortcutWinsOverANewDefault() throws {
        let preferences = testEnvironment.preferences
        let shiftCommand = NSEvent.ModifierFlags([.command, .shift]).rawValue
        let overridesKey = "shortcutOverrides"
        func install(_ overrides: [String: ShortcutStore.Combo], check: (NSMenu, ShortcutStore) throws -> Void) throws {
            let saved = try JSONEncoder().encode(overrides)
            preferences.defaults.set(saved, forKey: overridesKey)
            try withMainMenu { menu in
                let shortcuts = testEnvironment.services.shortcuts
                shortcuts.install(menu)
                try check(menu, shortcuts)
                #expect(preferences.defaults.data(forKey: overridesKey) == saved, "Your choices stay exactly as saved.")
                // Installing again changes nothing.
                let before = items(in: menu).map(keys)
                shortcuts.install(menu)
                #expect(items(in: menu).map(keys) == before)
                try check(menu, shortcuts)
                #expect(preferences.defaults.data(forKey: overridesKey) == saved)
            }
        }

        // Close already on ⇧⌘W: Close Window starts without a shortcut, in the menu, Settings and the shortcut list.
        try install(["performClose:": .init(key: "w", modifiers: shiftCommand)]) { menu, shortcuts in
            #expect(keys("performClose:", in: menu) == "⇧⌘W")
            #expect(keys("closeBrowserWindow:", in: menu) == "")
            #expect(shortcuts.combo(for: "closeBrowserWindow:") == .cleared)
            #expect(shortcuts.live("⇧⌘W") == "" && shortcuts.live("⌘W") == "⇧⌘W")
        }
        // Close without a shortcut: Close Window has its own.
        try install(["performClose:": .cleared]) { menu, shortcuts in
            #expect(keys("performClose:", in: menu) == "")
            #expect(keys("closeBrowserWindow:", in: menu) == "⇧⌘W")
            #expect(shortcuts.combo(for: "closeBrowserWindow:").display == "⇧⌘W")
        }
        // Close Window's own choice stands.
        try install(["performClose:": .init(key: "w", modifiers: shiftCommand),
                     "closeBrowserWindow:": .init(key: "w", modifiers: NSEvent.ModifierFlags([.command, .option]).rawValue)]) { menu, shortcuts in
            #expect(keys("closeBrowserWindow:", in: menu) == "⌥⌘W")
            #expect(shortcuts.combo(for: "closeBrowserWindow:").display == "⌥⌘W")
        }
        // Forward on ⇧⌘]: Show Next Tab is quiet, and its ⌃⇥ alias stays, as its command has no keys of your choosing.
        try install(["goForward:": .init(key: "]", modifiers: shiftCommand)]) { menu, shortcuts in
            #expect(keys("goForward:", in: menu) == "⇧⌘]")
            #expect(keys("showNextPaneTab:", in: menu) == "")
            #expect(shortcuts.combo(for: "showNextPaneTab:") == .cleared)
            #expect(keys("showNextPaneTab:~1", in: menu) == "⌃⇥")
            #expect(keys("showPreviousPaneTab:", in: menu) == "⇧⌘[")
        }
        let paneKeys = ShortcutStore.Combo(key: "\\", modifiers: NSEvent.ModifierFlags([.command, .control]).rawValue)
        try install([StrataCommand.focusOtherPane.id: paneKeys]) { menu, shortcuts in
            #expect(keys(StrataCommand.focusOtherPane.id, in: menu) == paneKeys.display)
            #expect(keys(StrataCommand.swapPanes.id, in: menu) == "")
            #expect(shortcuts.live(paneKeys.display) == "")
        }
        // Without choices every command has its built-in shortcut.
        withMainMenu { menu in
            let builtIn = items(in: menu).map { ($0, keys($0)) }
            preferences.defaults.removeObject(forKey: overridesKey)
            testEnvironment.services.shortcuts.install(menu)
            for (item, keys) in builtIn {
                #expect(self.keys(item) == keys, "\(item.identifier?.rawValue ?? item.title)")
            }
        }
    }
}
