import AppKit
import Combine
import StrataActions

extension NSToolbarItem.Identifier {
    static let customActions = Self("customActions")
}

/// AppKit owns customization and drawing; only the saved layout belongs to the window's preferences.
final class BrowserToolbar {
    static let defaults: [NSToolbarItem.Identifier] = [
        .toggleSidebar, .sidebarMode, .sidebarTrackingSeparator, .back, .forward, .flexibleSpace, .pathBar,
        .flexibleSpace, .viewMode, .dualPane, .share, .transfers, .search, .inspectorTrackingSeparator, .toggleInspector,
    ]
    static let commands: [StrataCommand] = [
        .newFolder, .newFile, .moveToTrash, .copyToOtherPane, .moveToOtherPane, .swapPanes, .compareWithOtherPane, .connectToServer,
        .openInTerminal, .compress, .compressWithOptions, .toggleQuickLook, .reloadFolder, .toggleHiddenFiles, .toggleShelf, .showCommandPalette,
    ]
    static func identifier(_ command: StrataCommand) -> NSToolbarItem.Identifier { .init("command." + command.id) }
    /// The label under a toolbar icon; the customization palette and the tooltip keep the full menu title.
    static func label(_ command: StrataCommand) -> String {
        switch command.id {
        case StrataCommand.copyToOtherPane.id: String(localized: "Copy To", comment: "Toolbar button label: copy the selection to the other pane")
        case StrataCommand.moveToOtherPane.id: String(localized: "Move To", comment: "Toolbar button label: move the selection to the other pane")
        case StrataCommand.compareWithOtherPane.id: String(localized: "Sync", comment: "Toolbar button label: compare and sync the two panes")
        case StrataCommand.connectToServer.id: String(localized: "Connect", comment: "Toolbar button label: connect to a server")
        default: command.title
        }
    }
    static func command(_ id: NSToolbarItem.Identifier) -> StrataCommand? { commands.first { identifier($0) == id } }
    static var allowed: [NSToolbarItem.Identifier] {
        // AppKit rejects duplicate commands if one is also present in the default set.
        defaults + commands.map(identifier).filter { !defaults.contains($0) } + [.customActions, .space]
    }

    static func allowed(in services: BrowserServices) -> [NSToolbarItem.Identifier] {
        if let catalog = services.customActions.catalog, catalog.revision != nil {
            return allowed + catalog.actions.map { .init($0.commandID) }
        }
        // AppKit must be able to restore these slots before the first catalog read finishes.
        return allowed + (layout(services.preferences.toolbarItems) ?? []).filter { CustomAction.commandID($0.rawValue) != nil }
    }

    private static let maximumStandardItems = 64
    private static let maximumItems = maximumStandardItems + CustomAction.maximumActions

    static func pruneActions(in preferences: Prefs, using catalog: ActionCatalog?) {
        guard let catalog, catalog.revision != nil, let stored = preferences.toolbarItems,
              stored.count <= maximumItems else { return }
        let ids = Set(catalog.actions.map(\.id))
        let kept = stored.filter { raw in
            guard let id = CustomAction.commandID(raw) else { return true }
            return ids.contains(id)
        }
        if kept.count != stored.count { preferences.toolbarItems = kept }
    }

    static func configure(_ item: NSToolbarItem, action: CustomAction?, shortcuts: ShortcutStore) {
        let title = action?.name ?? String(localized: "Custom Actions")
        let keys = action.map { shortcuts.combo(for: $0.commandID).display } ?? ""
        item.label = title
        item.paletteLabel = title
        item.toolTip = keys.isEmpty ? title : title + " (" + keys + ")"
        item.image = NSImage(systemSymbolName: action?.icon ?? CustomAction.defaultSymbol, accessibilityDescription: title)
        item.isEnabled = action?.enabled == true
    }

    /// AppKit creates this menu on demand. Keep the wrench in its existing state column, beside the display-mode
    /// checkmarks, rather than adding an image column that indents only Customize Toolbar.
    static func withAlignedContextMenu(_ dispatch: () -> Void) {
        let observation = ContextMenuAlignment(center: .default)
        defer { observation.stop() }
        dispatch()
    }

    private final class ContextMenuAlignment: NSObject {
        private let center: NotificationCenter

        init(center: NotificationCenter) {
            self.center = center
            super.init()
            // These synchronous AppKit notifications stay on the event's main actor, including native menu updates.
            for name in [NSMenu.didAddItemNotification, NSMenu.didChangeItemNotification] {
                center.addObserver(self, selector: #selector(align(_:)), name: name, object: nil)
            }
        }

        func stop() { center.removeObserver(self) }

        @objc private func align(_ notification: Notification) {
            guard let menu = notification.object as? NSMenu, menu.showsStateColumn else { return }
            for item in menu.items where item.action == #selector(NSWindow.runToolbarCustomizationPalette(_:)) && item.view == nil && item.state == .off {
                guard let image = item.image else { continue }
                item.image = nil
                item.offStateImage = image
            }
        }
    }

    /// Ignore obsolete identifiers and duplicate controls, retaining repeated spacers and an intentionally empty bar.
    static func layout(_ stored: [String]?) -> [NSToolbarItem.Identifier]? {
        guard let stored, stored.count <= maximumItems else { return nil }
        let actions = Set(stored.compactMap(CustomAction.commandID))
        guard actions.count <= CustomAction.maximumActions, stored.count - actions.count <= maximumStandardItems else { return nil }
        let supported = Set(allowed)
        var seen: Set<NSToolbarItem.Identifier> = []
        let ids: [NSToolbarItem.Identifier] = stored.map { NSToolbarItem.Identifier(rawValue: $0) }.filter {
            (supported.contains($0) || CustomAction.commandID($0.rawValue) != nil)
                && ($0 == .flexibleSpace || $0 == .space || seen.insert($0).inserted)
        }
        return !stored.isEmpty && ids.isEmpty ? nil : ids
    }

    /// With an overflow menu, AppKit collapses Search at the end of its section and expands it when Transfers
    /// appears after it. A shared layout must also work in dual pane, where Location can be hidden.
    static func movingTransfersBeforeSearch(_ stored: [String], dualPaneAddressBars: Bool) -> [String]? {
        guard let items = layout(stored), let search = items.firstIndex(of: .search) else { return nil }
        let end = items[search...].prefix { $0 != .inspectorTrackingSeparator }
            .filter { $0 != .pathBar || !dualPaneAddressBars }
        guard end == [.search, .transfers] else { return nil }

        // Restoration keeps the first occurrence. Exchange every occurrence so a duplicate can't take over
        // Search's position when Location reappears. Leave all other slots, including unknown controls, intact.
        return stored.map { raw in
            switch NSToolbarItem.Identifier(rawValue: raw) {
            case .search: NSToolbarItem.Identifier.transfers.rawValue
            case .transfers: NSToolbarItem.Identifier.search.rawValue
            default: raw
            }
        }
    }

    /// Layouts saved before Transfers went ahead of Search are moved once; the user may put Search back afterwards.
    static func moveTransfersBeforeSearchOnce(in preferences: Prefs) {
        guard !preferences.toolbarTransfersMovedBeforeSearch else { return }
        if let stored = preferences.toolbarItems,
           let moved = movingTransfersBeforeSearch(stored, dualPaneAddressBars: preferences.dualPaneAddressBars) {
            preferences.toolbarItems = moved
        }
        preferences.toolbarTransfersMovedBeforeSearch = true
    }

    private var observations: [NSKeyValueObservation] = []

    private var changes: AnyCancellable?
    private var removingActions = false

    init(_ toolbar: NSToolbar, services: BrowserServices, window: NSWindow) {
        let preferences = services.preferences
        Self.pruneActions(in: preferences, using: services.customActions.catalog)
        Self.moveTransfersBeforeSearchOnce(in: preferences)
        toolbar.allowsUserCustomization = true
        // Native autosaving writes UserDefaults.standard, outside an injected environment.
        toolbar.autosavesConfiguration = false
        toolbar.displayMode = NSToolbar.DisplayMode(rawValue: UInt(preferences.toolbarDisplayMode)) ?? .iconOnly
        window.toolbar = toolbar
        // AppKit only accepts itemIdentifiers after attachment. Restore before observing to keep the initial
        // default items from overwriting the user's saved choices.
        if let items = Self.layout(preferences.toolbarItems), toolbar.itemIdentifiers != items {
            toolbar.itemIdentifiers = items
        }
        observations = [
            toolbar.observe(\.itemIdentifiers, options: [.new]) { [weak self] toolbar, _ in
                MainActor.assumeIsolated {
                    guard self?.removingActions == false else { return }
                    preferences.toolbarItems = toolbar.itemIdentifiers.map(\.rawValue)
                }
            },
            toolbar.observe(\.displayMode, options: [.new]) { toolbar, _ in
                MainActor.assumeIsolated { preferences.toolbarDisplayMode = Int(toolbar.displayMode.rawValue) }
            },
        ]
        let shortcuts = services.shortcuts
        let keys = shortcuts.changes.filter { $0 == .shortcuts }.prepend(.shortcuts)
        changes = services.customActions.$catalog.combineLatest(keys).sink { [weak self, weak toolbar, weak shortcuts] catalog, _ in
            guard let toolbar, let shortcuts else { return }
            self?.refreshActions(in: toolbar, catalog: catalog, shortcuts: shortcuts)
        }
    }

    private func refreshActions(in toolbar: NSToolbar, catalog: ActionCatalog?, shortcuts: ShortcutStore) {
        // Open windows can have different layouts. Removing a stale button must not save this window's layout.
        removingActions = true
        defer { removingActions = false }
        for item in toolbar.items.reversed() {
            guard let id = CustomAction.commandID(item.itemIdentifier.rawValue) else { continue }
            let action = catalog?.actions.first { $0.id == id }
            if action == nil, catalog?.revision != nil {
                toolbar.removeItem(identifier: item.itemIdentifier)
            } else {
                Self.configure(item, action: action, shortcuts: shortcuts)
            }
        }
    }
}

extension BrowserWindowController {
    func toolbarCommandAvailable(_ command: StrataCommand) -> Bool {
        guard !isClosed, window?.attachedSheet == nil, window?.toolbar?.customizationPaletteIsRunning != true else { return false }
        if let editor = window?.firstResponder as? NSTextView, editor.isEditable { return false }
        return validateCommand(command, item: command.menuItem())
    }

    /// Dispatch immediately through the same validator and explicit owner as the palette. A removed palette item or
    /// an item from another window cannot redirect a command to this window's current selection.
    @objc func performToolbarCommand(_ sender: NSToolbarItem) {
        guard window?.toolbar?.items.contains(where: { $0 === sender }) == true,
              let command = BrowserToolbar.command(sender.itemIdentifier), toolbarCommandAvailable(command),
              let target = commandTarget(command) else { return }
        NSApp.sendAction(command.action, to: target, from: command.menuItem())
    }

    @objc func customizeToolbar(_ sender: Any?) {
        guard !isClosed, window?.attachedSheet == nil else { return }
        window?.toolbar?.runCustomizationPalette(sender)
    }

    /// Keyboard Search and Go to Folder remain available after their controls have been removed from the toolbar.
    func revealToolbarItem(_ id: NSToolbarItem.Identifier) {
        guard !isClosed, let toolbar = window?.toolbar else { return }
        toolbar.isVisible = true
        if !toolbar.itemIdentifiers.contains(id) {
            toolbar.insertItem(withItemIdentifier: id, at: toolbar.items.count)
            // AppKit can defer attaching the new item until layout. Editing needs its window immediately.
            window?.contentView?.superview?.layoutSubtreeIfNeeded()
        }
    }

    func toolbarDidRemoveItem(_ notification: Notification) {
        guard let item = notification.userInfo?[NSToolbarUserInfoKey.itemKey.rawValue] as? NSToolbarItem else { return }
        toolbarItems.forget(item)
    }
}
