import AppKit
import Testing
@testable import Strata
@testable import StrataActions

@MainActor struct ShortcutSettingsTests {
    private let environment: IndependentEnvironment
    private let menu = NSMenu()
    private let first = ActionFixtures.action()
    private let second = ActionFixtures.action("Convert")
    private var shortcuts: ShortcutStore { environment.services.shortcuts }
    private var catalog: CustomActionStore { environment.services.customActions }

    init() async throws {
        _ = NSApplication.shared
        environment = try IndependentEnvironment()
        menu.addItem(StrataCommand.duplicate.menuItem())
        menu.addItem(MainMenu.customActionsMenu())
        shortcuts.install(menu)
        await catalog.reload()
        try await catalog.save([first, second], replacing: .empty)
    }

    @Test func malformedActionShortcutsCannotReachTheMenu() throws {
        let item = try #require(menu.items.last?.submenu?.items.first)
        for key in ["\0", "ab", "a\0b"] {
            let invalid = ShortcutStore.Combo(key: key, modifiers: NSEvent.ModifierFlags.command.rawValue)
            try #require(!invalid.isUsable)
            shortcuts.set(invalid, for: first.commandID)
            #expect(shortcuts.combo(for: first.commandID) == .cleared && item.keyEquivalent.isEmpty)
            let saved = try JSONEncoder().encode([first.commandID: invalid])
            environment.defaults.set(saved, forKey: "shortcutOverrides")
            shortcuts.install(menu)
            #expect(shortcuts.combo(for: first.commandID) == .cleared)
            #expect(menu.items.last?.submenu?.items.first?.keyEquivalent.isEmpty == true)
        }
    }

    @Test func aMissingWindowCannotTakeAnotherCommandsKeysOrStartRecording() throws {
        let other = StrataCommand.duplicate.id, original = shortcuts.combo(for: other)
        try #require(!original.key.isEmpty)
        let pending = try #require(ShortcutChange(shortcuts, original, to: first.commandID))
        pending.apply(in: nil)
        #expect(shortcuts.combo(for: other) == original && shortcuts.combo(for: first.commandID) == .cleared)

        let button = RecorderButton(store: shortcuts, id: first.commandID, title: first.name)
        let title = button.title
        button.performClick(nil)
        #expect(button.title == title)
    }

    @Test func lateConsentCannotDisplaceANewerAssignmentOrAReplacedCommand() async throws {
        let keys = shortcuts.combo(for: StrataCommand.duplicate.id)
        let older = try #require(ShortcutChange(shortcuts, keys, to: first.commandID))
        shortcuts.set(keys, for: second.commandID)
        older.commit()
        #expect(shortcuts.combo(for: second.commandID) == keys)
        #expect(shortcuts.combo(for: first.commandID) == .cleared)
        let beforeEdit = try #require(ShortcutChange(shortcuts, keys, to: first.commandID))
        let renamed = ActionFixtures.action("Different", id: first.id)
        try await catalog.save([renamed, second], replacing: #require(catalog.available))
        beforeEdit.commit()
        #expect(shortcuts.combo(for: second.commandID) == keys)
        #expect(shortcuts.combo(for: first.commandID) == .cleared)
        let current = try #require(ShortcutChange(shortcuts, keys, to: renamed.commandID))
        current.commit()
        #expect(shortcuts.combo(for: second.commandID) == .cleared)
        #expect(shortcuts.combo(for: renamed.commandID) == keys)
        shortcuts.reset(renamed.commandID)
        current.commit()
        #expect(shortcuts.combo(for: renamed.commandID) == .cleared)
    }

    @Test func aSystemCommandAddedDuringAnAlertKeepsItsKeys() throws {
        let keys = shortcuts.combo(for: StrataCommand.duplicate.id)
        let change = try #require(ShortcutChange(shortcuts, keys, to: first.commandID))
        let item = menu.addItem(withTitle: "System", action: #selector(NSWindow.performClose(_:)), keyEquivalent: keys.key)
        item.keyEquivalentModifierMask = keys.flags
        change.commit()
        #expect(shortcuts.combo(for: first.commandID) == .cleared)
        #expect(shortcuts.combo(for: StrataCommand.duplicate.id) == keys)
    }

    @Test func reassigningMoveToTrashKeepsOtherShortcutsOffDeleteImmediately() throws {
        let trash = StrataCommand.moveToTrash, delete = StrataCommand.deleteImmediately
        let alternate = delete.menuItem()
        alternate.isAlternate = true
        menu.insertItem(trash.menuItem(), at: 1)
        menu.insertItem(alternate, at: 2)
        shortcuts.install(menu)
        let primary = ShortcutStore.Combo(key: "p", modifiers: NSEvent.ModifierFlags.control.rawValue)
        let keys = ShortcutStore.Combo(key: "p", modifiers: primary.flags.union(.option).rawValue)
        let actionItem = try #require(menu.items.last?.submenu?.items.first)
        try #require(ShortcutChange(shortcuts, keys, to: first.commandID)).commit()
        try #require(ShortcutChange(shortcuts, primary, to: trash.id)).commit()
        #expect(actionItem.keyEquivalent == keys.key && actionItem.keyEquivalentModifierMask == keys.flags)
        #expect(shortcuts.combo(for: trash.id) == primary)
        #expect(alternate.keyEquivalent.isEmpty && shortcuts.combo(for: delete.id) == .cleared)
        #expect(shortcuts.live("⌥⌘⌫").isEmpty)

        shortcuts.reset(first.commandID)
        #expect(alternate.keyEquivalent == keys.key && alternate.keyEquivalentModifierMask == keys.flags)
        #expect(shortcuts.live("⌥⌘⌫") == keys.display)
        #expect(shortcuts.systemConflict(for: keys) == alternate.title)
        let system = menu.addItem(withTitle: "System", action: #selector(NSWindow.performClose(_:)), keyEquivalent: keys.key)
        system.keyEquivalentModifierMask = keys.flags
        shortcuts.set(primary, for: trash.id)
        #expect(alternate.keyEquivalent.isEmpty && shortcuts.systemConflict(for: keys) == system.title)
        menu.removeItem(system)
        shortcuts.reset(trash.id)
        shortcuts.set(keys, for: trash.id)
        #expect(shortcuts.combo(for: trash.id) == keys && alternate.keyEquivalent.isEmpty)
    }

    private final class Editor: NSView {
        var allowsResigning = false
        override var acceptsFirstResponder: Bool { true }
        override func resignFirstResponder() -> Bool { allowsResigning }
    }

    @Test func onlyTheAttachedFirstResponderRecordsAndClosingReleasesIt() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let root = try #require(window.contentView)
        let editor = Editor()
        root.addSubview(editor)
        try #require(window.makeFirstResponder(editor))
        weak var released: RecorderButton?
        try autoreleasepool {
            let button = RecorderButton(store: shortcuts, id: first.commandID, title: first.name)
            released = button
            let normal = button.title
            root.addSubview(button)
            button.performClick(nil)
            #expect(window.firstResponder === editor && button.title == normal)
            editor.allowsResigning = true
            button.performClick(nil)
            try #require(window.firstResponder === button && button.title != normal)
            NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: window)
            #expect(button.title == normal)
            button.performClick(nil)
            try #require(button.title != normal)
            window.makeFirstResponder(nil)
            button.removeFromSuperview()
            #expect(button.title == normal)
        }
        #expect(released == nil)
        #expect(shortcuts.overrides.isEmpty)
    }

    @Test func menuObserversAndPendingEditsReleaseTheirShortcutStore() throws {
        weak var released: ShortcutStore?
        let change = try autoreleasepool {
            let store = ShortcutStore(preferences: environment.preferences, actions: catalog)
            released = store
            return try #require(ShortcutChange(store, .cleared, to: first.commandID))
        }
        #expect(released == nil)
        environment.preferences.confirmCustomActions = false
        change.commit()
        #expect(shortcuts.overrides.isEmpty)
    }
}
