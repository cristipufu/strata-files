import AppKit

/// Tabs inside a side of the window: opening, showing, focusing and closing them. Each change is checked once, before
/// anything changes, and then carried out by steps that cannot refuse.
extension BrowserWindowController {
    func side(of tab: Pane) -> Int? {
        sides.firstIndex { side in side.tabs.contains { $0 === tab } }
    }

    /// The tab, on show or not, whose browser this is.
    func tab(of browser: BrowserViewController) -> Pane? {
        allPanes.first { $0.browser === browser }
    }

    func isOnShow(_ tab: Pane) -> Bool {
        panes.contains { $0 === tab }
    }

    /// The titles of each side's tabs: all that a tab in the background changes in its window.
    func updateTabStrips() {
        let visible = showsTabStrips
        for side in sides {
            side.container.setStrip(visible: visible)
            guard visible else { continue }
            let items = side.tabs.map { tab in
                let title = tab.title
                return PaneTabItem(id: ObjectIdentifier(tab), title: title.text, symbol: title.symbol)
            }
            side.container.strip.show(items, shown: ObjectIdentifier(side.pane), focused: side.pane === pane)
        }
    }

    /// What a tab missed in the background, caught up once now that it is shown: where it was to go first, the index's
    /// changes and switch for its search, and what a window coming forward reads again for its panes.
    func catchUp(_ tab: Pane) {
        let missedChanges = tab.missedIndexChanges, missedSwitch = tab.missedIndexSwitch
        tab.missedIndexChanges = nil
        tab.missedIndexSwitch = false
        if let deferred = tab.deferred {
            go(deferred, in: tab, recordHistory: false, countVisit: false)
        } else if missedSwitch {
            tab.search.indexSwitched()
        } else if let missedChanges, tab.search.affects(missedChanges) {
            tab.search.run()
        }
        services.git.invalidate(containing: tab.location)
        tab.browser.serverCommands.resumePendingRefresh()
        tab.browser.rereadTags()
        tab.browser.refreshVolumeSpaceIfVisible()
    }

    /// A folder entry read for `tab` arrived: the Inspector and status follow only the focused pane.
    func refreshPanelsIfFocused(_ tab: Pane?) {
        guard let tab, tab === pane else { return }
        refreshPanels()
    }

    var canChangeTabs: Bool {
        canChangeSides && window?.attachedSheet == nil && !allPanes.contains { $0.browser.renameConfirmationPending }
    }

    /// Ends a text edit while its tab is still on show, the way clicking into the other pane does, then asks again:
    /// a rename that has to be confirmed now waits for its answer, and the change is refused.
    func prepareTabChange() -> Bool {
        guard canChangeTabs else { return false }
        if let window, let editor = window.firstResponder as? NSTextView, editor.isFieldEditor {
            // A field delegate can change the tabs or begin another drag before AppKit returns.
            let previous = sides, focused = pane, preview = tabFileDrag
            guard window.makeFirstResponder(nil), pane === focused, tabFileDrag === preview,
                  sides.elementsEqual(previous, by: {
                      $0.container === $1.container && $0.shown == $1.shown && $0.tabs.elementsEqual($1.tabs, by: ===)
                  }) else { return false }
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
        takeOut(index, ofSide: side, showing: shownAfter)
        tab.stopBackgroundWork()
        keepFocusInFocusedPane()
        updateHeaders()
        return true
    }

    /// In dual pane both sides show their strip as soon as either has two tabs, so the file lists stay level.
    var showsTabStrips: Bool {
        sides.contains { $0.tabs.count > 1 }
    }

    /// Moves `tab`, the same pane with all it has and does, to `position` (nil: the end) in the other side, where it is
    /// shown and focused. Its old side keeps the tab it showed, or shows a neighbour as when a tab closes. A side's
    /// only tab stays.
    @discardableResult
    func moveTab(_ tab: Pane, toSide target: Int, at position: Int? = nil) -> Bool {
        guard let source = side(of: tab), source != target, sides.indices.contains(target),
              let index = sides[source].tabs.firstIndex(where: { $0 === tab }),
              let shownAfter = PaneTabOrder.shownAfterClosing(index, shown: sides[source].shown, count: sides[source].tabs.count),
              prepareTabChange() else { return false }
        takeOut(index, ofSide: source, showing: shownAfter)
        let count = sides[target].tabs.count
        let destination = PaneTabOrder.clamped(position ?? count, count: count)
        sides[target].tabs.insert(tab, at: destination)
        if destination <= sides[target].shown { sides[target].shown += 1 }
        putOnShow(tab, inSide: target)
        focus(tab)
        return true
    }

    /// View ▸ Swap Panes: each side goes where the other was, with its tabs and all they have and do. The focus stays with
    /// its pane, so the next command reaches the same files.
    @objc func swapPanes(_ sender: Any?) {
        guard isDualPane, prepareTabChange(), let moving = sides.first(where: { $0.pane !== pane }) else { return }
        changeSides {
            guard split.panes.moveAcross(moving.container), !isClosed else { return }
            sides.swapAt(0, 1)
            moving.pane.browser.reattached()
            keepFocusInFocusedPane()
            invalidateComparisonsIfNeeded()
            updateHeaders()
        }
    }

    /// Moves `tab` within its side to `index` (an index into the list without it); the tab on show stays on show.
    @discardableResult
    func reorderTab(_ tab: Pane, to index: Int) -> Bool {
        guard let side = side(of: tab), let from = sides[side].tabs.firstIndex(where: { $0 === tab }),
              let shown = PaneTabOrder.shownAfterMoving(from: from, to: index, shown: sides[side].shown, count: sides[side].tabs.count),
              prepareTabChange() else { return false }
        sides[side].tabs.remove(at: from)
        sides[side].tabs.insert(tab, at: index)
        sides[side].shown = shown
        updateTabStrips()
        return true
    }

    /// Leaves `tab` its side's only tab, on show; the others close as panes close.
    func closeOtherTabs(than tab: Pane) {
        guard let side = side(of: tab), sides[side].tabs.count > 1, prepareTabChange() else { return }
        let others = sides[side].tabs.filter { $0 !== tab }
        putOnShow(tab, inSide: side)
        sides[side].tabs = [tab]
        sides[side].shown = 0
        others.forEach { $0.stopBackgroundWork() }
        keepFocusInFocusedPane()
        updateHeaders()
    }

    /// What the strip of `container`'s side does: a click focuses a tab, its close button closes it, and + opens a tab
    /// in that side at the folder it shows.
    func wireStrip(of container: PaneSideViewController) {
        let strip = container.strip
        strip.onSelect = { [weak self] id in
            guard let self, let target = tab(withID: id) else { return }
            focusTab(target)
        }
        strip.onClose = { [weak self] id in
            guard let self, let target = tab(withID: id) else { return }
            closeTab(target)
        }
        strip.onNew = { [weak self, weak container] in
            guard let self, let side = sides.firstIndex(where: { $0.container === container }) else { return }
            openPaneTab(at: sides[side].pane.location, inSide: side)
        }
        strip.tabMenu = { [weak self] id in
            guard let self, let target = tab(withID: id) else { return nil }
            return tabMenu(for: target)
        }
        strip.dragToken = { [weak self] id in
            guard let self, let target = tab(withID: id) else { return nil }
            return dragToken(for: target)
        }
        strip.fileDrop = { [weak self, weak container] id, info in
            guard let self, canChangeTabs, let side = sides.first(where: { $0.container === container }),
                  let tab = side.tabs.first(where: { ObjectIdentifier($0) == id }) else { return nil }
            return PaneTabFileDrop(info, on: tab)
        }
        strip.onFileHover = { [weak self] id, drag in
            guard let self, let target = tab(withID: id) else { return }
            previewTab(target, drag: drag)
        }
        strip.onFileDragEnd = { [weak self] drag in self?.endTabPreview(drag: drag) }
        strip.onDrop = { [weak self, weak container] token, position in
            guard let self, let side = sides.firstIndex(where: { $0.container === container }) else { return false }
            return dropTab(token: token, onSide: side, at: position)
        }
    }

    /// A tab's context menu. Move Tab to Other Pane is there in dual pane only.
    func tabMenu(for tab: Pane) -> NSMenu? {
        guard let side = side(of: tab) else { return nil }
        let several = sides[side].tabs.count > 1
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(MenuAction.item(String(localized: "New Tab"), enabled: true) { [weak self, weak tab] in
            guard let self, let tab, let side = self.side(of: tab) else { return }
            openPaneTab(at: tab.location, inSide: side)
        })
        menu.addItem(MenuAction.item(String(localized: "Close Tab", comment: "Accessibility and menu: closes a pane's tab"),
                                     enabled: several) { [weak self, weak tab] in
            guard let self, let tab else { return }
            closeTab(tab)
        })
        menu.addItem(MenuAction.item(String(localized: "Close Other Tabs", comment: "Menu: closes every tab of a pane but this one"),
                                     enabled: several) { [weak self, weak tab] in
            guard let self, let tab else { return }
            closeOtherTabs(than: tab)
        })
        if isDualPane {
            menu.addItem(MenuAction.item(String(localized: "Move Tab to Other Pane", comment: "Menu: moves a pane's tab to the other pane"),
                                         enabled: several) { [weak self, weak tab] in
                guard let self, let tab, let side = self.side(of: tab) else { return }
                moveTab(tab, toSide: 1 - side)
            })
        }
        return menu
    }

    func tab(withID id: ObjectIdentifier) -> Pane? {
        allPanes.first { ObjectIdentifier($0) == id }
    }

    /// Takes the tab at `index` out of `side`; when it was on show, the tab at `shownAfter` (an index into the list
    /// without it) is put on show first.
    private func takeOut(_ index: Int, ofSide side: Int, showing shownAfter: Int) {
        if sides[side].shown == index {
            putOnShow(sides[side].tabs[shownAfter < index ? shownAfter : shownAfter + 1], inSide: side)
        }
        sides[side].tabs.remove(at: index)
        sides[side].shown = shownAfter
    }

    private func putOnShow(_ tab: Pane, inSide side: Int) {
        let leaving = sides[side].pane
        guard leaving !== tab, let index = sides[side].tabs.firstIndex(where: { $0 === tab }) else { return }
        leaving.tabWillHide()
        sides[side].shown = index
        if leaving === pane { activate(tab) }
        leaving.browser.inspectorShows([])
        sides[side].container.show(tab.host)
        tab.browser.reattached()
        catchUp(tab)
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
