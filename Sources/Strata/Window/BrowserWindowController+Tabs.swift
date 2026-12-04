import AppKit

/// Tabs inside a side of the window: opening, showing, focusing and closing them. Each change is checked once, before
/// anything changes, and then carried out by steps that cannot refuse.
extension BrowserWindowController {
    func side(of tab: Pane) -> Int? {
        sides.firstIndex { side in side.tabs.contains { $0 === tab } }
    }

    var canChangeTabs: Bool {
        !isClosed && window?.attachedSheet == nil && !allPanes.contains { $0.browser.renameConfirmationPending }
    }

    /// Ends a text edit while its tab is still on show, the way clicking into the other pane does, then asks again:
    /// a rename that has to be confirmed now waits for its answer, and the change is refused.
    func prepareTabChange() -> Bool {
        guard canChangeTabs else { return false }
        if let window, let editor = window.firstResponder as? NSTextView, editor.isFieldEditor {
            guard window.makeFirstResponder(nil) else { return false }
        }
        return canChangeTabs
    }

    /// A new tab at `url` in `side` (the focused one when nil), right after the tab on show; it is shown and focused.
    @discardableResult
    func openPaneTab(at url: URL, inSide side: Int? = nil) -> Pane? {
        guard let side = side ?? self.side(of: pane), sides.indices.contains(side), prepareTabChange() else { return nil }
        let tab = Pane(location: url, services: services)
        configure(tab)
        sides[side].tabs.insert(tab, at: PaneTabOrder.insertion(afterShown: sides[side].shown))
        go(.folder(tab.location), in: tab, recordHistory: false)
        putOnShow(tab, inSide: side)
        focus(tab)
        return tab
    }

    /// Puts `tab` on show in its side. Focus stays where it is: if that side has focus, the tab becomes the focused pane.
    @discardableResult
    func showTab(_ tab: Pane) -> Bool {
        guard let side = side(of: tab), prepareTabChange() else { return false }
        let sideHasFocus = sides[side].pane === pane
        putOnShow(tab, inSide: side)
        if sideHasFocus { window?.makeFirstResponder(tab.browser.focusView) }
        keepFocusInFocusedPane()
        return true
    }

    /// Shows `tab` and gives its side the focus, also for a tab already on show: what a click on a tab does.
    @discardableResult
    func focusTab(_ tab: Pane) -> Bool {
        guard let side = side(of: tab), prepareTabChange() else { return false }
        putOnShow(tab, inSide: side)
        focus(tab)
        return true
    }

    /// Closes `tab` as a pane is closed: its work stops. A side's only tab stays, and the focus never moves to the other side.
    @discardableResult
    func closeTab(_ tab: Pane) -> Bool {
        guard let side = side(of: tab), let index = sides[side].tabs.firstIndex(where: { $0 === tab }),
              let shownAfter = PaneTabOrder.shownAfterClosing(index, shown: sides[side].shown, count: sides[side].tabs.count),
              prepareTabChange() else { return false }
        if sides[side].pane === tab {
            let neighbour = sides[side].tabs[shownAfter < index ? shownAfter : shownAfter + 1]
            putOnShow(neighbour, inSide: side)
        }
        tab.stopBackgroundWork()
        sides[side].tabs.remove(at: index)
        sides[side].shown = shownAfter
        keepFocusInFocusedPane()
        return true
    }

    private func putOnShow(_ tab: Pane, inSide side: Int) {
        let leaving = sides[side].pane
        guard leaving !== tab, let index = sides[side].tabs.firstIndex(where: { $0 === tab }) else { return }
        sides[side].shown = index
        if leaving === pane { activate(tab) }
        leaving.browser.inspectorShows([])
        sides[side].container.show(tab.host)
        tab.browser.reattached()
        invalidateComparisonsIfNeeded()
        updateChrome()
        refreshPanels()
    }

    private func focus(_ tab: Pane) {
        activate(tab)
        window?.makeFirstResponder(tab.browser.focusView)
    }

    private func keepFocusInFocusedPane() {
        guard (window?.firstResponder as? NSView)?.isDescendant(of: pane.host.view) != true else { return }
        focusList()
    }
}
