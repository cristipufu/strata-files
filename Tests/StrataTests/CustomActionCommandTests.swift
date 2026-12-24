import AppKit
import Testing
@testable import Strata
@testable import StrataActions
@testable import StrataFiles
@testable import StrataQueue

@MainActor struct CustomActionCommandTests {
    private let keys = ShortcutStore.Combo(key: "p", modifiers: NSEvent.ModifierFlags([.command, .control, .option]).rawValue)

    private func install(_ shortcuts: ShortcutStore) throws -> NSMenu {
        let app = NSApplication.shared
        let saved = (app.windowsMenu, app.helpMenu, app.servicesMenu)
        defer { app.windowsMenu = saved.0; app.helpMenu = saved.1; app.servicesMenu = saved.2 }
        let menu = MainMenu.build()
        shortcuts.install(menu)
        return try #require(menu.items.flatMap { $0.submenu?.items ?? [] }.first { $0.identifier == .customActionsMenu }?.submenu)
    }

    @Test func theFileMenuCannotSilentlySkipAnOfferedConfirmation() async throws {
        let tree = try TestTree("a", "ab", "other/a")
        let action = ActionFixtures.action()
        let owner = try await ActionBrowser(tree.root, actions: [action])
        defer { owner.close() }
        let controller = owner.controller, shortcuts = controller.services.shortcuts
        let browser = owner.browser, menu = try install(shortcuts)
        let chosen = tree.url("a")
        browser.select([chosen])
        try #require(controller.window?.makeFirstResponder(browser.focusView) == true)
        shortcuts.set(keys, for: action.commandID)
        let offered = try #require(menu.items.first)
        try #require(controller.validateMenuItem(offered))
        #expect(offered.title == action.name + "…")
        owner.environment.preferences.confirmCustomActions = false
        let direct = try #require(menu.items.first)
        let context = try owner.item()
        #expect(direct.title == action.name && direct.title == context.title)
        #expect(direct.keyEquivalent == keys.key && direct.keyEquivalentModifierMask == keys.flags)
        #expect(!controller.validateMenuItem(offered))
        controller.performCustomAction(offered)
        await owner.settle()
        #expect(owner.sheets.alerts.isEmpty && owner.environment.services.transfers.jobs.isEmpty)
        #expect(await owner.recording.calls.isEmpty)

        controller.performCustomAction(direct)
        await owner.settle()
        #expect(await owner.recording.calls.map(\.arguments) == [[chosen.path]])
        owner.environment.preferences.confirmCustomActions = true
        #expect(!controller.validateMenuItem(direct))
        let restored = try #require(menu.items.first)
        #expect(restored.title == offered.title && restored.keyEquivalent == keys.key)
        controller.performCustomAction(restored)
        await owner.settle()
        #expect(owner.sheets.alerts.first?.buttons.count == 2)
        owner.sheets.replies.first?(.alertSecondButtonReturn)
        #expect(await owner.recording.calls.count == 1)
        #expect(tree.snapshot() == ["a", "ab", "other/", "other/a"])
    }

    @Test func anIndependentPaletteShowsOnlyItsOwnShortcuts() async throws {
        let tree = try TestTree("a")
        let left = try await ActionBrowser(tree.root), right = try await ActionBrowser(tree.root)
        defer { left.close(); right.close() }
        let command = StrataCommand.duplicate
        for owner in [left, right] {
            _ = try install(owner.controller.services.shortcuts)
            owner.browser.select([tree.url("a")])
        }
        let shortcuts = left.controller.services.shortcuts
        shortcuts.set(keys, for: command.id)
        #expect(left.controller.paletteCommand(command)?.shortcut == keys.display)
        #expect(right.controller.paletteCommand(command)?.shortcut == "⌘D")
        shortcuts.set(.cleared, for: command.id)
        let cleared = try #require(left.controller.paletteCommand(command))
        #expect(cleared.shortcut == nil)
        #expect(right.controller.paletteCommand(command)?.shortcut == "⌘D")
        #expect(tree.snapshot() == ["a"])
    }

    @Test func shortcutsFollowIDsThroughEditsConflictsAndRemoval() async throws {
        let environment = try IndependentEnvironment()
        let store = environment.services.customActions, shortcuts = environment.services.shortcuts
        let menu = try install(shortcuts)
        let first = ActionFixtures.action(), second = ActionFixtures.action("Convert")
        #expect(first.commandID != ActionFixtures.action(first.name).commandID)
        await store.reload()
        try await store.save([first, second], replacing: .empty)
        #expect(shortcuts.combo(for: first.commandID) == .cleared)
        shortcuts.set(.init(key: "a", modifiers: 0), for: first.commandID)
        #expect(!shortcuts.isCustomized(first.commandID))
        let duplicate = shortcuts.combo(for: StrataCommand.duplicate.id)
        #expect(shortcuts.conflict(for: duplicate, except: first.commandID)?.id == StrataCommand.duplicate.id)
        shortcuts.set(duplicate, for: first.commandID)
        #expect(shortcuts.combo(for: StrataCommand.duplicate.id) == .cleared)
        #expect(shortcuts.conflict(for: duplicate, except: second.commandID)?.id == first.commandID)
        shortcuts.set(duplicate, for: second.commandID)
        #expect(shortcuts.combo(for: first.commandID) == .cleared)
        shortcuts.resetAll()
        #expect(shortcuts.combo(for: StrataCommand.duplicate.id) == duplicate)
        #expect(shortcuts.combo(for: second.commandID) == .cleared)
        shortcuts.set(keys, for: first.commandID)
        shortcuts.set(.cleared, for: first.commandID)
        #expect(!shortcuts.isCustomized(first.commandID))
        shortcuts.set(keys, for: first.commandID)
        let renamed = ActionFixtures.action("Export PDF", id: first.id)
        try await store.save([second, renamed], replacing: #require(store.available))
        let commands = shortcuts.commands.filter { $0.menu == String(localized: "Custom Actions") }
        #expect(commands.map(\.title) == [second.name, renamed.name])
        #expect(commands.allSatisfy { $0.defaultCombo == .cleared })
        #expect(menu.items[1].keyEquivalent == keys.key && menu.items[1].keyEquivalentModifierMask == keys.flags)
        #expect(shortcuts.combo(for: renamed.commandID) == keys)
        shortcuts.set(duplicate, for: second.commandID)
        try await store.save([second], replacing: #require(store.available))
        #expect(shortcuts.overrides[first.commandID] == nil && shortcuts.combo(for: second.commandID) == duplicate)
        shortcuts.set(keys, for: first.commandID)
        let replacement = ActionFixtures.action(first.name)
        try await store.save([replacement, second], replacing: #require(store.available))
        #expect(shortcuts.combo(for: replacement.commandID) == .cleared && shortcuts.overrides[first.commandID] == nil)
        shortcuts.reset(second.commandID)
        #expect(!shortcuts.isCustomized(second.commandID))
    }

    @Test func theShortcutReferenceShowsOnlyAssignedActionsAndTracksEdits() async throws {
        let environment = try IndependentEnvironment()
        let store = environment.services.customActions, shortcuts = environment.services.shortcuts
        let reference = ShortcutsWindowController(store: shortcuts, restoresFrame: false)
        let root = try #require(reference.window?.contentView)
        defer { reference.window?.contentView = nil }
        func contains(_ title: String, in view: NSView) -> Bool {
            (view as? NSTextField)?.stringValue == title || view.subviews.contains { contains(title, in: $0) }
        }
        let first = ActionFixtures.action("Compress my photos")
        await store.reload()
        try await store.save([first], replacing: .empty)
        #expect(!contains(first.name, in: root))
        shortcuts.set(keys, for: first.commandID)
        #expect(contains(first.name, in: root))
        let search = try #require(root.subviews.compactMap { $0 as? NSSearchField }.first)
        search.stringValue = keys.display
        reference.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: search))
        #expect(contains(first.name, in: root))
        let renamed = ActionFixtures.action("Resize my photos", id: first.id)
        try await store.save([renamed], replacing: #require(store.available))
        #expect(contains(renamed.name, in: root) && !contains(first.name, in: root))
        shortcuts.resetAll()
        #expect(!contains(renamed.name, in: root))
    }

    @Test func systemShortcutsRemainReservedWhenTheCatalogChanges() async throws {
        let environment = try IndependentEnvironment(), menu = NSMenu()
        let shortcuts = environment.services.shortcuts, store = environment.services.customActions
        menu.addItem(MainMenu.customActionsMenu())
        shortcuts.install(menu)
        let system = menu.addItem(withTitle: "System", action: #selector(NSWindow.performClose(_:)), keyEquivalent: keys.key)
        system.keyEquivalentModifierMask = keys.flags
        await store.reload()
        try await store.save([ActionFixtures.action()], replacing: .empty)
        #expect(shortcuts.systemConflict(for: keys) == system.title)
        #expect(!shortcuts.commands.contains { $0.title == system.title })
    }

    @Test func restorationWaitsForAnAuthenticatedCatalogAndUpdatesAllWindows() async throws {
        let tree = try TestTree("a.txt"), environment = try IndependentEnvironment()
        let services = environment.services, preferences = environment.preferences, storage = environment.storage
        let first = ActionFixtures.action(), second = ActionFixtures.action("Convert", enabled: false)
        let catalog = try await ActionRepository(storage: storage).save([first, second], replacing: nil)
        services.shortcuts.overrides = [first.commandID: keys, StrataCommand.duplicate.id: .cleared]
        let menu = try install(services.shortcuts)
        let ids: [NSToolbarItem.Identifier] = [.init(first.commandID), .space, .customActions, .init(second.commandID), .back]
        preferences.toolbarItems = ids.map(\.rawValue)
        let owner = BrowserWindowController(location: tree.root, services: services)
        defer { owner.close() }
        let toolbar = try #require(owner.window?.toolbar)
        #expect(toolbar.itemIdentifiers == ids)
        let button = try #require(toolbar.items.first)
        #expect(!owner.validateToolbarItem(button))
        #expect(services.shortcuts.overrides[first.commandID] == keys)
        let file = storage.url(ActionRepository.filename)
        let intact = try Data(contentsOf: file)
        try Data(intact.dropLast()).write(to: file)
        await services.customActions.reload()
        #expect(services.customActions.available == nil)
        #expect(preferences.toolbarItems == ids.map(\.rawValue) && services.shortcuts.overrides[first.commandID] == keys)
        try intact.write(to: file)
        await services.customActions.reload()
        #expect(menu.items.first?.keyEquivalent == keys.key)
        #expect(!menu.items.contains { $0.identifier?.rawValue == second.commandID })
        #expect(services.shortcuts.combo(for: StrataCommand.duplicate.id) == .cleared)
        #expect(toolbar.itemIdentifiers == ids && button.label == first.name && button.toolTip?.contains(keys.display) == true)
        #expect(!owner.validateToolbarItem(toolbar.items[3]))
        let reopened = BrowserWindowController(location: tree.root, services: services)
        defer { reopened.close() }
        #expect(reopened.window?.toolbar?.itemIdentifiers == ids)
        var draft = ActionDraft(first)
        draft.name = "Renamed"
        draft.symbol = "terminal"
        let edited = try draft.definition(among: [first, second])
        try await services.customActions.save([second, edited], replacing: catalog)
        #expect(toolbar.itemIdentifiers == ids && toolbar.items.first === button)
        #expect(button.label == edited.name && button.paletteLabel == edited.name)
        #expect(button.image?.name() == NSImage(systemSymbolName: draft.symbol, accessibilityDescription: nil)?.name())
        #expect(reopened.window?.toolbar?.items.first?.label == edited.name)
        services.shortcuts.reset(edited.commandID)
        #expect(button.toolTip == edited.name)
        try await services.customActions.save([second], replacing: #require(services.customActions.available))
        let kept = Array(ids.dropFirst())
        #expect(toolbar.itemIdentifiers == kept && reopened.window?.toolbar?.itemIdentifiers == kept)
        #expect(preferences.toolbarItems == kept.map(\.rawValue))
        #expect(tree.snapshot() == ["a.txt"])
    }

    @Test func aNewWindowDropsOnlyUnknownActionButtonsAfterTheCatalogLoads() async throws {
        let tree = try TestTree("keep")
        let environment = try IndependentEnvironment(), services = environment.services
        let live = ActionFixtures.action()
        await services.customActions.reload()
        try await services.customActions.save([live], replacing: .empty)
        let stale = ActionFixtures.action("Removed")
        let kept: [NSToolbarItem.Identifier] = [.back, .space, .init(live.commandID), .space, .customActions]
        services.preferences.toolbarItems = [stale.commandID] + kept.map(\.rawValue)
        let owner = BrowserWindowController(location: tree.root, services: services)
        defer { owner.close() }
        #expect(owner.window?.toolbar?.itemIdentifiers == kept)
        #expect(services.preferences.toolbarItems == kept.map(\.rawValue))
        #expect(tree.snapshot() == ["keep"])
    }

    @Test func savedSymbolsAndToolbarIdentifiersAreBoundedAndBackwardCompatible() throws {
        let original = ActionFixtures.action()
        let data = try JSONEncoder().encode(original)
        var fields = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        for symbol in [nil, "not.a.real.symbol", "lock"] {
            fields["symbol"] = symbol
            let action = try JSONDecoder().decode(CustomAction.self, from: JSONSerialization.data(withJSONObject: fields))
            #expect(action.icon == (symbol == "lock" ? "lock" : CustomAction.defaultSymbol))
            #expect(ActionDraft(action).symbol == action.icon)
            #expect(try JSONDecoder().decode(CustomAction.self, from: JSONEncoder().encode(action)) == action)
        }
        let id = original.commandID
        #expect(BrowserToolbar.layout([id, id, id + "\0extra", "customAction.bad", "obsolete"]) == [.init(id)])
        let full = (0..<CustomAction.maximumActions).map { _ in ActionFixtures.action().commandID }
        #expect(BrowserToolbar.layout(full + BrowserToolbar.defaults.map(\.rawValue))?.count == full.count + BrowserToolbar.defaults.count)
        #expect(!BrowserToolbar.defaults.contains(.customActions))
    }

    @Test func menuAndButtonReviewOnlyTheFocusedSelectionAndRequireRun() async throws {
        let tree = try TestTree("left/a.txt", "left/ab.txt", "right/a.txt", "right/b.pdf")
        let before = tree.snapshot()
        let action = ActionFixtures.action(scope: .files, extensions: ["txt"])
        let owner = try await ActionBrowser(tree.url("left"), other: tree.url("right"), actions: [action])
        defer { owner.close() }
        let controller = owner.controller, shortcuts = controller.services.shortcuts
        let menu = try install(shortcuts)
        shortcuts.set(keys, for: action.commandID)
        let command = try #require(menu.items.first)
        #expect(command.keyEquivalent == keys.key && command.target == nil)
        let toolbar = try #require(controller.window?.toolbar)
        let id = NSToolbarItem.Identifier(action.commandID)
        let allowed = controller.toolbarAllowedItemIdentifiers(toolbar)
        #expect(allowed.contains(id) && allowed.contains(.customActions))
        toolbar.itemIdentifiers = [id]
        let button = try #require(toolbar.items.first)
        let left = controller.panes[0].browser, right = controller.panes[1].browser
        for mode in BrowserViewMode.ordered {
            left.setMode(mode, remember: false)
            try #require(controller.window?.makeFirstResponder(left.focusView) == true)
            left.select([tree.url("left/a.txt"), tree.url("left/ab.txt")])
            #expect(left.selectedURLs.count == 2, "\(mode)")
            #expect(controller.validateMenuItem(command) && controller.validateToolbarItem(button), "\(mode)")
            #expect(left.selectedActionOrigin()?.inputs.paths == left.selectedURLs.map(\.path), "\(mode)")
        }
        left.setMode(.list, remember: false)
        left.select([tree.url("left/a.txt")])
        right.select([tree.url("right/a.txt")])
        controller.window?.makeFirstResponder(left.focusView)
        #expect(controller.validateMenuItem(command) && controller.validateToolbarItem(button))
        // Unshown windows do not participate in the app's key-window responder chain.
        command.target = controller
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: keys.flags,
                                                timestamp: 0, windowNumber: controller.window?.windowNumber ?? 0, context: nil,
                                                characters: keys.key, charactersIgnoringModifiers: keys.key,
                                                isARepeat: false, keyCode: 35))
        #expect(menu.performKeyEquivalent(with: event))
        await owner.settle()
        let cancel = try #require(owner.sheets.replies.first)
        #expect(await owner.recording.calls.isEmpty)
        cancel(.alertSecondButtonReturn)
        cancel(.alertFirstButtonReturn)
        await owner.settle()
        #expect(await owner.recording.calls.isEmpty)
        controller.window?.makeFirstResponder(right.focusView)
        right.select([tree.url("right/b.pdf")])
        #expect(!controller.validateMenuItem(command) && !controller.validateToolbarItem(button))
        controller.performActionButton(button)
        #expect(right.actionSession.task == nil)
        right.select([tree.url("right/a.txt")])
        controller.performActionButton(button)
        await owner.settle()
        #expect(owner.sheets.replies.count == 2 && controller.services.transfers.jobs.isEmpty)
        let run = try #require(owner.sheets.replies.last)
        run(.alertFirstButtonReturn)
        await owner.settle()
        controller.window?.makeFirstResponder(left.focusView)
        controller.performCustomAction(command)
        await owner.settle()
        let approveLeft = try #require(owner.sheets.replies.last)
        approveLeft(.alertFirstButtonReturn)
        await owner.settle()
        #expect(await owner.recording.calls.map(\.arguments) == [[tree.url("right/a.txt").path], [tree.url("left/a.txt").path]])
        #expect(tree.snapshot() == before)
    }

    @Test func keepingACommandAndAnUnfinishedCheckCannotKeepItsWindowOrPaneAlive() async throws {
        let tree = try TestTree("a", "ab", "other/a")
        let gate = PreviewReadGate<CustomAction.Tool>()
        let targets = ActionTargets(inspect: { _ in try await gate.read() }, shortcuts: { [] })
        let action = ActionFixtures.action()
        var owner: ActionBrowser? = try await ActionBrowser(tree.root, actions: [action], targets: targets)
        let environment = try #require(owner?.environment)
        environment.preferences.confirmCustomActions = false
        let recording = try #require(owner?.recording)
        weak var controller: BrowserWindowController?
        weak var pane: Pane?
        weak var browser: BrowserViewController?
        let choice = try autoreleasepool {
            let current = try #require(owner)
            controller = current.controller
            pane = current.controller.pane
            browser = current.browser
            let toolbar = try #require(current.controller.window?.toolbar)
            toolbar.itemIdentifiers = [.customActions, .init(action.commandID)]
            let dropdown = try #require(toolbar.items.first as? ActionMenuToolbarItem)
            current.browser.select([tree.url("a")])
            current.controller.window?.makeFirstResponder(current.browser.focusView)
            dropdown.menuNeedsUpdate(dropdown.menu)
            let item = try #require(dropdown.menu.items.first)
            #expect(item.target === current.browser)
            current.browser.runCustomAction(item)
            return item
        }
        let work = try #require(owner?.browser.actionSession.task)
        await gate.waitUntilStarted()
        autoreleasepool {
            owner?.close()
            owner = nil
        }
        #expect(work.isCancelled)
        // Let AppKit finish closing the window while the tool inspection is still suspended.
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        #expect(controller == nil)
        #expect(pane == nil)
        #expect(browser == nil)
        #expect(choice.target == nil)
        gate.finish(.success(ActionFixtures.tool))
        await work.value
        #expect(await recording.calls.isEmpty)
        #expect(environment.services.transfers.jobs.isEmpty)
        #expect(tree.snapshot() == ["a", "ab", "other/", "other/a"])
    }

    @Test func toolbarMenuMatchesContextAndCannotFollowAnotherPaneOrTab() async throws {
        let tree = try TestTree("left/a.txt", "right/a.txt")
        let actions = [ActionFixtures.action("First"), ActionFixtures.action("Disabled", enabled: false),
                       ActionFixtures.action("Other", extensions: ["pdf"]), ActionFixtures.action("Last", background: true)]
        var shown: [SettingID] = []
        let owner = try await ActionBrowser(tree.url("left"), other: tree.url("right"), actions: actions,
                                            showSetting: { shown.append($0) })
        defer { owner.close() }
        let controller = owner.controller, browser = controller.panes[0].browser
        let toolbar = try #require(controller.window?.toolbar)
        toolbar.itemIdentifiers = [.customActions]
        let dropdown = try #require(toolbar.items.first as? ActionMenuToolbarItem)
        let delegate = try #require(dropdown.menu.delegate as? ActionMenuToolbarItem)
        controller.services.shortcuts.set(keys, for: actions[0].commandID)
        controller.window?.makeFirstResponder(browser.focusView)
        browser.select([])
        delegate.menuNeedsUpdate(dropdown.menu)
        #expect(dropdown.menu.items.first?.isEnabled == false)
        #expect(!dropdown.menu.items.contains { $0.representedObject is CustomActionRequest })
        browser.manageCustomActions(try #require(dropdown.menu.items.last))
        #expect(shown == [.customActions])
        browser.select([tree.url("left/a.txt")])
        let context = try #require(owner.submenu(in: browser.contextMenu()))
        delegate.menuNeedsUpdate(dropdown.menu)
        #expect(dropdown.menu.items.map(\.title) == context.items.map(\.title))
        let choice = try #require(dropdown.menu.items.first)
        #expect(choice.keyEquivalent == keys.key && choice.image != nil)
        #expect(browser.actionSession.task == nil && owner.sheets.alerts.isEmpty)
        controller.focusOtherPane(nil)
        browser.runCustomAction(choice)
        #expect(browser.actionSession.task == nil)
        controller.window?.makeFirstResponder(browser.focusView)
        delegate.menuNeedsUpdate(dropdown.menu)
        let current = try #require(dropdown.menu.items.first)
        browser.runCustomAction(current)
        await owner.settle()
        let reply = try #require(owner.sheets.replies.first)
        let tab = try #require(controller.openPaneTab(at: tree.url("right")))
        await tab.browser.directoryReads.task?.value
        tab.browser.select([tree.url("right/a.txt")])
        reply(.alertFirstButtonReturn)
        #expect(controller.closeTab(tab))
        browser.runCustomAction(current)
        await owner.settle()
        #expect(owner.sheets.alerts.count == 1 && controller.services.transfers.jobs.isEmpty)
        #expect(tree.snapshot() == ["left/", "left/a.txt", "right/", "right/a.txt"])
    }

    @Test func staleCommandsForeignButtonsAndEditingCannotStartAReview() async throws {
        let tree = try TestTree("a", "ab")
        let action = ActionFixtures.action()
        var windows = BrowserWindows.headless
        windows.sheet = { _, _, reply in reply(.alertSecondButtonReturn) }
        weak var key: NSWindow?
        windows.acceptsFileCommands = { $0 === key }
        let environment = try IndependentEnvironment(windows: windows, actionTargets: ActionFixtures.targets)
        let store = environment.services.customActions
        await store.reload()
        try await store.save([action], replacing: .empty)
        let controller = BrowserWindowController(location: tree.root, services: environment.services)
        let other = BrowserWindowController(location: tree.root, services: environment.services)
        defer { controller.close(); other.close() }
        let browser = controller.browser
        await browser.directoryReads.task?.value
        browser.setMode(.list, remember: false)
        key = controller.window
        let menu = try install(controller.services.shortcuts)
        let command = try #require(menu.items.first)
        let toolbar = try #require(controller.window?.toolbar)
        let id = NSToolbarItem.Identifier(action.commandID)
        toolbar.itemIdentifiers = [id]
        let removed = try #require(toolbar.items.first)
        toolbar.itemIdentifiers = []
        toolbar.itemIdentifiers = [id]
        let button = try #require(toolbar.items.first)
        let preview = try #require(controller.toolbar(toolbar, itemForItemIdentifier: id, willBeInsertedIntoToolbar: false))
        controller.window?.makeFirstResponder(browser.focusView)
        browser.select([tree.url("a")])
        #expect(controller.validateMenuItem(command))
        key = other.window
        #expect(!controller.validateMenuItem(command) && !controller.validateToolbarItem(button))
        controller.performCustomAction(command)
        controller.performActionButton(button)
        #expect(browser.actionSession.task == nil)
        key = controller.window
        #expect(!controller.validateToolbarItem(removed) && !controller.validateToolbarItem(preview))
        controller.performActionButton(removed)
        controller.performActionButton(preview)
        #expect(browser.actionSession.task == nil)
        let search = NSSearchField()
        browser.view.addSubview(search)
        try #require(controller.window?.makeFirstResponder(search) == true)
        #expect(!controller.validateMenuItem(command) && !controller.validateToolbarItem(button))
        controller.performCustomAction(command)
        controller.performActionButton(button)
        #expect(browser.actionSession.task == nil)
        controller.window?.makeFirstResponder(browser.focusView)
        search.removeFromSuperview()
        browser.renameSelection(nil)
        #expect(browser.inlineRename.isEditing && !controller.validateMenuItem(command) && !controller.validateToolbarItem(button))
        controller.performCustomAction(command)
        controller.performActionButton(button)
        browser.inlineRename.cancel()
        controller.window?.makeFirstResponder(browser.focusView)
        let renamed = ActionFixtures.action("New", id: action.id)
        try await store.save([renamed], replacing: #require(store.available))
        #expect(!controller.validateMenuItem(command))
        controller.performCustomAction(command)
        #expect(browser.actionSession.task == nil)
        let latest = try #require(menu.items.first)
        #expect(controller.validateMenuItem(latest))
        try await store.save([], replacing: #require(store.available))
        controller.performCustomAction(latest)
        controller.performActionButton(button)
        #expect(toolbar.items.isEmpty && browser.actionSession.task == nil)
        #expect(controller.services.transfers.jobs.isEmpty)
        #expect(tree.snapshot() == ["a", "ab"])
    }

    @Test func changingSelectionDuringShortcutVerificationDropsTheRequest() async throws {
        let tree = try TestTree("a", "ab")
        let held = HeldProgress<Int, CustomAction.Tool>()
        let targets = ActionTargets(inspect: { _ in await held.read { _ in } }, shortcuts: { [] })
        let owner = try await ActionBrowser(tree.root, targets: targets)
        defer { owner.close() }
        let menu = try install(owner.controller.services.shortcuts)
        owner.controller.window?.makeFirstResponder(owner.browser.focusView)
        owner.browser.select([tree.url("a")])
        owner.controller.performCustomAction(try #require(menu.items.first))
        let check = try #require(owner.browser.actionSession.task)
        await held.started(1)
        owner.browser.select([tree.url("ab")])
        owner.browser.select([tree.url("a")])
        await held.finish(0, with: ActionFixtures.tool)
        await check.value
        #expect(check.isCancelled && owner.sheets.alerts.isEmpty)
        #expect(await owner.recording.calls.isEmpty)
        #expect(tree.snapshot() == ["a", "ab"])
    }
}
