import AppKit
import StrataActions

extension BrowserWindowController {
    // Match the focus required by file Services. A responder-chain lookup can fall through a panel to the main window.
    var actionBrowser: BrowserViewController? {
        guard !isClosed, let window, services.windows.acceptsFileCommands(window),
              window.attachedSheet == nil, window.toolbar?.customizationPaletteIsRunning != true,
              browser.commandWindow === window, browser.isOnShow(), !browser.isLoadingFolder,
              window.firstResponder === browser.focusView, !browser.inlineRename.isEditing else { return nil }
        return browser
    }

    private func startAction(_ id: UUID) {
        guard let browser = actionBrowser, let origin = browser.selectedActionOrigin(),
              origin.action(id, in: browser) != nil else { return }
        browser.actionSession.start(CustomActionRequest(origin: origin, id: id))
    }

    @objc func performCustomAction(_ item: NSMenuItem) {
        guard let id = services.shortcuts.registeredAction(item) else { return }
        startAction(id)
    }

    func ownsActionButton(_ item: NSToolbarItem) -> Bool {
        window?.toolbar?.items.contains(where: { $0 === item }) == true
    }

    @objc func performActionButton(_ item: NSToolbarItem) {
        guard ownsActionButton(item), let id = CustomAction.commandID(item.itemIdentifier.rawValue) else { return }
        startAction(id)
    }

    @objc func manageActionCommands(_ sender: NSMenuItem) {
        guard !isClosed, window?.attachedSheet == nil else { return }
        services.showSetting(.customActions)
    }
}

final class ActionMenuToolbarItem: NSMenuToolbarItem, NSMenuDelegate {
    private weak var owner: BrowserWindowController?
    private var choices: CustomActionsMenu?

    init(owner: BrowserWindowController) {
        self.owner = owner
        super.init(itemIdentifier: .customActions)
        label = String(localized: "Custom Actions")
        paletteLabel = label
        toolTip = label
        image = NSImage(systemSymbolName: CustomAction.defaultSymbol, accessibilityDescription: label)
        menu = NSMenu(title: label)
        menu.delegate = self
        menu.autoenablesItems = false
        // Give the native control a menu even before AppKit asks for the first selection.
        menuNeedsUpdate(menu)
    }

    var activeBrowser: BrowserViewController? {
        guard owner?.window?.toolbar?.items.contains(where: { $0 === self }) == true else { return nil }
        return owner?.actionBrowser
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        choices?.cancelLookup()
        choices = nil
        menu.removeAllItems()
        guard let owner, !owner.isClosed else { return }
        if let browser = activeBrowser, let origin = browser.selectedActionOrigin(),
           let actions = owner.services.customActions.available?.actions.filter(origin.inputs.matches), !actions.isEmpty {
            choices = CustomActionsMenu(origin: origin, actions: actions, toolbarItem: self)
            choices?.menuNeedsUpdate(menu)
        } else {
            menu.addItem(withTitle: String(localized: "No Actions"), action: nil, keyEquivalent: "").isEnabled = false
            CustomActionsMenu.addManagement(to: menu, browser: owner.browser)
        }
    }

    func menuDidClose(_ menu: NSMenu) {
        choices?.menuDidClose(menu)
        choices = nil
    }
}
