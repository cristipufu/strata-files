import AppKit

/// The commands for a side's tabs: Close takes the focused side's tab on show while it has several, Close Window
/// takes the window, Show Next and Previous Tab cycle that side's tabs (or the window's native tabs), and Move Tab to
/// Other Pane sends the tab on show across.
extension BrowserWindowController {
    var focusedSideHasSeveralTabs: Bool {
        guard !isClosed, let side = side(of: pane) else { return false }
        return sides[side].tabs.count > 1
    }

    /// Closes the focused side's tab on show, when that side has several.
    @discardableResult
    func closeShownTab() -> Bool {
        guard focusedSideHasSeveralTabs else { return false }
        return closeTab(pane)
    }

    @objc func closeBrowserWindow(_ sender: Any?) {
        guard canChangeTabs else { return }
        window?.performClose(nil)
    }

    @objc func showNextPaneTab(_ sender: Any?) { cycleTabs(by: 1) }

    @objc func showPreviousPaneTab(_ sender: Any?) { cycleTabs(by: -1) }

    @objc func moveTabToOtherPane(_ sender: Any?) {
        guard canMoveShownTab, let side = side(of: pane) else { return }
        moveTab(pane, toSide: 1 - side)
    }

    /// Whether the tab commands can run now; nil for any other action.
    func validateTabCommand(_ item: NSMenuItem) -> Bool? {
        switch item.action {
        case #selector(closeBrowserWindow(_:)):
            let offered = focusedSideHasSeveralTabs
            item.isHidden = !offered
            return offered && canChangeTabs
        case #selector(showNextPaneTab(_:)), #selector(showPreviousPaneTab(_:)):
            return canCycleTabs
        case #selector(moveTabToOtherPane(_:)):
            return canMoveShownTab
        default:
            return nil
        }
    }

    private var canCycleTabs: Bool {
        guard canChangeTabs, let window else { return false }
        return focusedSideHasSeveralTabs || services.windows.tabs(window).count > 1
    }

    private var canMoveShownTab: Bool {
        isDualPane && focusedSideHasSeveralTabs && canChangeTabs
    }

    /// The focused side's tab `step` places from the one on show, wrapping around; without several, the window's
    /// native tabs as before.
    private func cycleTabs(by step: Int) {
        guard canCycleTabs else { return }
        guard focusedSideHasSeveralTabs, let side = side(of: pane) else {
            if step > 0 { window?.selectNextTab(nil) } else { window?.selectPreviousTab(nil) }
            return
        }
        let tabs = sides[side].tabs
        showTab(tabs[(sides[side].shown + step + tabs.count) % tabs.count])
    }
}

/// ⌘W and the menu: Close is the window's own `performClose:`, so its identity, key and any shortcut you gave it
/// stay; chosen from the menu while the focused side has several tabs, it closes that side's tab on show instead.
/// The title bar's close button and `performClose(nil)` always close the window.
extension BrowserWindow {
    static func closeTitle(closesTab: Bool) -> String {
        closesTab ? String(localized: "Close Tab", comment: "Accessibility and menu: closes a pane's tab")
                  : String(localized: "Close Window")
    }

    func closesTab(for sender: Any?) -> Bool {
        sender is NSMenuItem && (windowController as? BrowserWindowController)?.focusedSideHasSeveralTabs == true
    }

    override func performClose(_ sender: Any?) {
        if closesTab(for: sender) {
            (windowController as? BrowserWindowController)?.closeShownTab()
            return
        }
        super.performClose(sender)
    }

    override func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard item.action == #selector(performClose(_:)) else { return super.validateMenuItem(item) }
        let closesTab = closesTab(for: item)
        item.title = Self.closeTitle(closesTab: closesTab)
        if closesTab { return (windowController as? BrowserWindowController)?.canChangeTabs == true }
        return super.validateMenuItem(item)
    }
}
