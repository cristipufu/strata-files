import AppKit
import StrataIndex
import StrataModel
import StrataTheme

extension BrowserWindowController {
    // MARK: - Search

    /// Starts a search from outside the window (the `strata` command, URL scheme).
    func search(_ query: String, in scope: URL?) {
        go(.search(query, scope: scope))
    }

    /// The toolbar field searches the whole index, or with the index turned off the folder shown, which is read;
    /// typing in the list still filters the current folder.
    private func searchTextChanged(_ text: String) {
        let query = text.trimmingCharacters(in: .whitespaces)
        if query.isEmpty {
            if case .search = destination { leaveSearch() }
            return
        }
        // Spotlight answers tag searches, so they don't wait for the first index.
        let answeredBySpotlight = SpotlightQuery.parse(query) != nil
        guard services.index.isReady || !services.index.isOn || answeredBySpotlight else {
            // The index is still being built for the first time: filter this folder meanwhile.
            browser.setFilter(query)
            return
        }
        if case .search(_, let scope) = destination {
            destination = .search(query, scope: scope)
            if let title = ResultsTitle(destination) { window?.title = title.window }
            updateHeaders()
            pane.search.run()
        } else {
            let everywhere = services.index.isOn || answeredBySpotlight
            go(.search(query, scope: everywhere ? nil : location))
        }
    }

    /// Clearing the field returns to the folder the search started from.
    func leaveSearch() {
        if case .folder = pane.history.back.last {
            go(pane.history.back.removeLast(), recordHistory: false)
        } else {
            go(.folder(location), recordHistory: false)
        }
    }

    func searchBar(for owner: Pane, text: String, scope: URL?) -> SearchScopeBar {
        let bar = owner.searchBar(at: barPlacement)
        let revision = owner.navigationRevision
        let name = Places.displayName(scope ?? owner.location, copies: services.copies, names: services.folderNames)
        bar.setSummary(owner.search.summary)
        if bar.shows(revision: revision, folder: name) { return bar }
        bar.configure(folderName: name, everywhere: scope == nil, matchCase: IndexQuery.isCaseSensitive(text),
                      caseApplies: Self.caseApplies(text), revision: revision)
        let context = PaneSearchContext(self, pane: owner)
        bar.onScopeChange = { context.activate()?.changeSearchScope(everywhere: $0) }
        bar.onMatchCase = { context.activate()?.setSearchCase($0) }
        bar.onSave = { context.activate()?.saveSearch() }
        bar.onFilters = { anchor in
            guard let window = context.activate(), anchor.window === window.window else { return }
            SearchFiltersController(query: text, context: context).show(from: anchor)
        }
        return bar
    }

    func changeSearchScope(everywhere: Bool) {
        guard case .search(let text, _) = destination else { return }
        destination = .search(text, scope: everywhere ? nil : location)
        updateChrome()
        pane.search.run()
    }

    /// Whether Match Case means anything for `text`: not for Spotlight's searches or plain-English readings.
    static func caseApplies(_ text: String) -> Bool {
        SpotlightQuery.parse(text) == nil && NaturalQuery.interpret(text) == nil
    }

    /// Match Case: the same search with `case:` added or taken out (so a saved search keeps it).
    private func setSearchCase(_ on: Bool) {
        guard case .search(let text, let scope) = destination else { return }
        let updated = IndexQuery.settingCase(on, in: text)
        guard updated != text, !updated.isEmpty else { return }
        destination = .search(updated, scope: scope)
        updateChrome()
        pane.search.run()
    }

    private func saveSearch() {
        guard case .search(let text, let scope) = destination else { return }
        let saved = SavedSearch(name: text, query: text, scopePath: scope?.path)
        guard services.savedSearches.save(saved) else { return }
        split.sidebar.highlight(.search(saved))
    }

    /// Searches on show follow the index; one in a tab in the background notes what it missed and catches up once,
    /// when it is shown.
    @objc func indexChanged(_ notification: Notification? = nil) {
        let incoming = notification?.userInfo?[FileIndex.changesKey] as? IndexChanges ?? .all
        for p in allPanes where !isOnShow(p) && p.search.affects(incoming) { p.missIndexChanges(incoming) }
        guard panes.contains(where: { $0.search.affects(incoming) }) else { return }
        pendingSearchChanges.formUnion(incoming)
        indexRefresh.request { [weak self] in
            guard let self else { return }
            let changes = self.pendingSearchChanges
            self.pendingSearchChanges = IndexChanges()
            for p in allPanes where p.search.affects(changes) {
                if isOnShow(p) { p.search.refresh() } else { p.missIndexChanges(changes) }
            }
        }
    }

    @objc func indexPhaseChanged() {
        refreshStatus()
    }

    @objc func indexSwitched() {
        for p in allPanes {
            if isOnShow(p) { p.search.indexSwitched() } else { p.missedIndexSwitch = true }
        }
    }
}

extension BrowserWindowController: NSSearchFieldDelegate {
    func controlTextDidChange(_ notification: Notification) {
        guard let field = notification.object as? NSSearchField else { return }
        searchTextChanged(field.stringValue)
    }

    func searchFieldDidEndSearching(_ sender: NSSearchField) {
        if case .search = destination { leaveSearch() } else { browser.setFilter("") }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.moveDown(_:)):
            focusList()
            return true
        case #selector(NSResponder.insertNewline(_:)):
            focusList()
            browser.openSelection(nil)
            return true
        default:
            return false
        }
    }
}

extension BrowserWindowController: NSSharingServicePickerToolbarItemDelegate {
    func items(for pickerToolbarItem: NSSharingServicePickerToolbarItem) -> [Any] {
        browser.selectedURLs
    }
}
