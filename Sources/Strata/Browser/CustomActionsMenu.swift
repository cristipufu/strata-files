import AppKit
import Combine
import StrataActions

/// The context menu owns only the captured decision. Changing focus never changes what a command will receive.
@MainActor struct ActionOrigin {
    let selection: BrowserViewController.SelectionTarget
    let decision: PaneSelectionDecision
    let inputs: ActionSelection
    let revision: UUID
    let requiresConfirmation: Bool
    func matches(_ browser: BrowserViewController) -> Bool {
        guard selection.matches(browser), decision.isCurrent() else { return false }
        let current: [URL]
        if inputs.background {
            guard let folder = browser.actionBackground else { return false }
            current = [folder]
        } else {
            current = browser.selectedURLs
        }
        return current.count == inputs.paths.count && zip(current, inputs.paths).allSatisfy {
            FilePathKey($0.path) == FilePathKey($1) && browser.actionAvailableLocally($0)
        }
    }

    func currentCatalog(in browser: BrowserViewController) -> ActionCatalog? {
        guard let catalog = browser.services.customActions.available, catalog.revision == revision, matches(browser) else { return nil }
        return catalog
    }

    func action(_ id: UUID, in browser: BrowserViewController) -> CustomAction? {
        guard let catalog = currentCatalog(in: browser),
              let action = catalog.actions.first(where: { $0.id == id }), inputs.matches(action) else { return nil }
        return action
    }

    enum Invalidation { case editing, unavailable }

    func observeChanges(in store: CustomActionStore, notify: @escaping (Invalidation) -> Void) -> AnyCancellable {
        store.$busy.combineLatest(store.$catalog).dropFirst().sink { [revision] busy, catalog in
            if busy || catalog?.revision != revision {
                notify(busy || catalog != nil ? .editing : .unavailable)
            }
        }
    }
}

@MainActor final class CustomActionRequest {
    let origin: ActionOrigin
    let id: UUID
    let canStart: () -> Bool
    private(set) var claimed = false

    init(origin: ActionOrigin, id: UUID, canStart: @escaping () -> Bool = { true }) {
        self.canStart = canStart
        self.origin = origin
        self.id = id
    }

    func claim() -> Bool {
        guard !claimed else { return false }
        claimed = true
        return true
    }
}

/// A menu may outlive its originating pane. An index hit with incomplete metadata waits for verification.
@MainActor final class CustomActionsMenu: NSObject, NSMenuDelegate {
    private let menu: NSMenu
    private weak var toolbarItem: ActionMenuToolbarItem?
    private let origin: ActionOrigin
    private let actions: [CustomAction]
    private var resolved = false
    private var observation: AnyCancellable?
    private(set) var loading: Task<Void, Never>?

    init(origin: ActionOrigin, actions: [CustomAction], toolbarItem: ActionMenuToolbarItem? = nil) {
        menu = toolbarItem?.menu ?? NSMenu()
        self.toolbarItem = toolbarItem
        self.origin = origin
        self.actions = actions
        super.init()
        // All commands share a single immutable selection and catalog. Validate them together on opening.
        // Dispatch still verifies the actual item, even if AppKit kept a menu open during a change.
        menu.autoenablesItems = false
        if toolbarItem == nil { menu.delegate = self }
        if origin.inputs.needsLookup {
            menu.addItem(withTitle: String(localized: "Loading…"), action: nil, keyEquivalent: "").isEnabled = false
        } else {
            populate(actions)
        }
    }

    isolated deinit { cancelLookup() }

    static func item(with menu: NSMenu) -> NSMenuItem {
        let item = NSMenuItem(title: String(localized: "Custom Actions"), action: nil, keyEquivalent: "")
        item.image = NSImage(systemSymbolName: CustomAction.defaultSymbol, accessibilityDescription: nil)
        item.submenu = menu
        return item
    }

    var item: NSMenuItem {
        let item = Self.item(with: menu)
        item.representedObject = self
        return item
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        let browser = origin.selection.browser
        let current = browser.flatMap { origin.currentCatalog(in: $0) } != nil
        if current, let browser, observation == nil {
            observation = origin.observeChanges(in: browser.services.customActions) { [weak self] _ in
                self?.invalidate()
            }
        }
        if resolved {
            for item in menu.items {
                if let request = item.representedObject as? CustomActionRequest {
                    item.isEnabled = current && !request.claimed
                } else if item.action == #selector(BrowserViewController.manageCustomActions(_:)) {
                    item.isEnabled = browser != nil
                }
            }
            return
        }
        guard current, let browser else { return invalidate() }
        guard loading == nil else { return }
        browser.actionSession.replaceLookup(with: self)
        loading = Task { [weak self, inputs = origin.inputs] in
            let verified = try? await inputs.verify()
            guard !Task.isCancelled, let self else { return }
            loading = nil
            guard let browser = origin.selection.browser, origin.currentCatalog(in: browser) != nil else { return }
            populate(verified == nil ? [] : actions)
        }
    }

    func menuDidClose(_ menu: NSMenu) { cancelLookup() }

    func cancelLookup() {
        observation = nil
        loading?.cancel()
        loading = nil
    }

    private func invalidate() {
        cancelLookup()
        for item in menu.items where item.representedObject is CustomActionRequest { item.isEnabled = false }
        if !resolved { menu.items.first?.title = String(localized: "No Actions") }
    }

    private func populate(_ actions: [CustomAction]) {
        guard let browser = origin.selection.browser else { return }
        resolved = true
        menu.removeAllItems()
        if actions.isEmpty {
            menu.addItem(withTitle: ActionError.selection.localizedDescription, action: nil, keyEquivalent: "").isEnabled = false
        }
        for action in actions {
            let item = menu.addItem(withTitle: origin.title(for: action), action: #selector(BrowserViewController.runCustomAction(_:)), keyEquivalent: "")
            item.image = NSImage(systemSymbolName: action.icon, accessibilityDescription: nil)
            item.target = browser
            if let toolbarItem {
                let combo = browser.services.shortcuts.combo(for: action.commandID)
                item.keyEquivalent = combo.key
                item.keyEquivalentModifierMask = combo.flags
                item.representedObject = CustomActionRequest(origin: origin, id: action.id) { [weak toolbarItem, weak browser] in
                    guard let browser else { return false }
                    return toolbarItem?.activeBrowser === browser
                }
            } else {
                item.representedObject = CustomActionRequest(origin: origin, id: action.id)
            }
        }
        Self.addManagement(to: menu, browser: browser)
        if toolbarItem != nil { MenuImages.show(in: menu) }
    }

    static func addManagement(to menu: NSMenu, browser: BrowserViewController) {
        menu.addItem(.separator())
        let item = menu.addItem(withTitle: String(localized: "Manage Actions…"), action: #selector(BrowserViewController.manageCustomActions(_:)),
                                keyEquivalent: "")
        item.target = browser
    }
}

extension BrowserViewController {
    fileprivate var actionBackground: URL? {
        guard showsEditableFolder, isLoaded, !loading.hasPartialListing, accountBrowser == nil,
              effectiveMode != .columns || columnController?.hasCompleteListing == true else { return nil }
        return targetDirectory
    }

    fileprivate func actionAvailableLocally(_ url: URL) -> Bool {
        services.cloud.status(for: url)?.isPendingDownload != true
    }

    func customActionsItem(_ selection: SelectionTarget, entries: [FileEntry], background: Bool) -> NSMenuItem? {
        actionSession.replaceLookup(with: nil)
        guard let catalog = localActionCatalog, catalog.actions.contains(where: \.enabled) else { return nil }
        if entries.count > CustomAction.maximumItems {
            let menu = NSMenu()
            menu.addItem(withTitle: ActionError.tooMany.localizedDescription, action: nil, keyEquivalent: "").isEnabled = false
            CustomActionsMenu.addManagement(to: menu, browser: self)
            return CustomActionsMenu.item(with: menu)
        }
        guard let origin = actionOrigin(selection, entries: entries, background: background) else { return nil }
        let actions = catalog.actions.filter(origin.inputs.matches)
        guard !actions.isEmpty else { return nil }
        return CustomActionsMenu(origin: origin, actions: actions).item
    }

    private var localActionCatalog: ActionCatalog? {
        guard !isOnServer, !isInsideArchive, accountBrowser == nil else { return nil }
        return services.customActions.available
    }

    func canRunAction(_ id: UUID) -> Bool {
        guard let action = localActionCatalog?.actions.first(where: { $0.id == id }), action.enabled else { return false }
        let entries = selectedEntries
        guard let inputs = ActionSelection(entries: entries, backgroundFolder: nil, copies: services.copies) else { return false }
        return inputs.matches(action) && entries.allSatisfy { actionAvailableLocally($0.url) }
    }

    func selectedActionOrigin() -> ActionOrigin? {
        let entries = selectedEntries
        guard !entries.isEmpty, entries.count <= CustomAction.maximumItems else { return nil }
        return actionOrigin(SelectionTarget(browser: self, urls: entries.map(\.url)), entries: entries, background: false)
    }

    private func actionOrigin(_ selection: SelectionTarget, entries: [FileEntry], background: Bool) -> ActionOrigin? {
        guard let revision = localActionCatalog?.revision else { return nil }
        let folder = background ? actionBackground : nil
        guard background == entries.isEmpty, !background || folder != nil,
              let inputs = ActionSelection(entries: entries, backgroundFolder: folder, copies: services.copies) else { return nil }
        let origin = ActionOrigin(selection: selection, decision: currentSelectionDecision(), inputs: inputs, revision: revision)
        return origin.matches(self) ? origin : nil
    }

    func customActionRequest(_ item: NSMenuItem) -> CustomActionRequest? {
        guard item.target === self, let request = item.representedObject as? CustomActionRequest, !request.claimed, request.canStart(),
              request.origin.action(request.id, in: self) != nil else { return nil }
        return request
    }

    @objc func runCustomAction(_ item: NSMenuItem) {
        guard let request = customActionRequest(item) else { return }
        actionSession.start(request)
    }

    @objc func manageCustomActions(_ item: NSMenuItem) {
        guard item.target === self else { return }
        services.showSetting(.customActions)
    }
}

extension ActionOrigin {
    init(selection: BrowserViewController.SelectionTarget, decision: PaneSelectionDecision, inputs: ActionSelection, revision: UUID) {
        self.init(selection: selection, decision: decision, inputs: inputs, revision: revision,
                  requiresConfirmation: selection.browser?.services.preferences.confirmCustomActions ?? true)
    }

    func title(for action: CustomAction) -> String {
        requiresConfirmation ? action.name + "…" : action.name
    }
}
