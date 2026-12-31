import AppKit
import StrataModel

/// Search results, recent files and duplicate groups shown in place of the folder, and a message while they're found.
extension BrowserViewController {
    func showComputer(_ volumes: [Place], selection: [URL]? = nil) {
        let entries = volumes.map { volume in
            FileEntry(url: volume.url, name: volume.url.lastPathComponent, isDirectory: true, isPackage: false,
                      isHidden: false, isSymlink: false, isVolume: true, size: nil, modified: nil, created: nil,
                      added: nil, kind: "", contentType: nil, displayName: volume.title)
        }
        if selection != nil { clearFilter() }
        let requested = selection ?? pending.selection
        showResults(entries, total: entries.count, selection: selection, localizeNames: false)
        if entries.isEmpty, let requested, !requested.isEmpty { pending.selection = requested }
    }

    /// Shows `entries` (search results or recent files) in place of the folder, keeping their order until a column
    /// header is clicked. `total` is how many matched before the list was capped.
    func showResults(_ entries: [FileEntry], total: Int, selection requested: [URL]? = nil, localizeNames: Bool = true) {
        // A search refreshed because the index changed nearly always finds the same files: the list, its selection
        // and the Inspector stay as they are, and only rows whose size or date moved are redrawn.
        if isShowingResults, requested == nil, pending.selection == nil, case .matched = results.tally, loadError == nil, updateResultsInPlace(entries) {
            if localizeNames { localizeResultNames() }
            if results.tally != .matched(total) {
                results.tally = .matched(total)
                delegate?.browserContentDidChange(self)
            }
            return
        }
        // Read before switching to the list: in other views the list's own selection is stale and could point at a file
        // nobody picked.
        let selection = requested ?? pending.selection ?? selectedURLs
        enterResults()
        loading.showResults()
        cancelMetadataReads()
        results.tally = .matched(total)
        listing.replace(entries, preservingNodes: false, sort: sort)
        if localizeNames { localizeResultNames() }
        reloadList()
        pushContent()
        restoreSelection(selection)
        pending.selection = nil
        updateEmptyState()
        delegate?.browserContentDidChange(self)
        delegate?.browserSelectionDidChange(self)
    }

    /// When `entries` are the files already listed (in any order: a clicked column header sorts them), takes their new
    /// sizes and dates and returns true. Otherwise changes nothing and returns false.
    private func updateResultsInPlace(_ entries: [FileEntry]) -> Bool {
        guard let changed = listing.updateResults(entries, sorted: ordering.choice != nil) else { return false }
        guard !changed.isEmpty else { return true }
        var rowsToReload = IndexSet()
        for node in changed {
            let row = outlineView.row(forItem: node)
            if row >= 0 { rowsToReload.insert(row) }
        }
        outlineView.reloadData(forRowIndexes: inlineRename.except(rowsToReload, in: outlineView), columnIndexes: IndexSet(integersIn: 0..<outlineView.numberOfColumns))
        pushContent()
        delegate?.browserContentDidChange(self)
        if changed.contains(where: { outlineView.selectedRowIndexes.contains(outlineView.row(forItem: $0)) }) {
            delegate?.browserSelectionDidChange(self)
        }
        return true
    }

    /// Shows groups of files under header rows, all expanded (duplicate sets).
    func showGroups(_ groups: [ResultGroup], summary: String) {
        let selection = pending.selection ?? selectedURLs
        enterResults()
        loading.showResults()
        cancelMetadataReads()
        results.tally = .summary(summary)
        listing.replaceGroups(groups)
        localizeResultNames()
        reloadList()
        outlineView.expandItem(nil, expandChildren: true)
        pushContent()
        restoreSelection(selection)
        pending.selection = nil
        updateEmptyState()
        delegate?.browserContentDidChange(self)
        delegate?.browserSelectionDidChange(self)
    }

    func showGroups(_ groups: [(title: String, detail: String, entries: [FileEntry])], summary: String) {
        showGroups(groups.map { ResultGroup(title: $0.title, detail: $0.detail, entries: $0.entries) }, summary: summary)
    }

    /// Resolve index hits' visible names without blocking search or changing their file identities.
    private func localizeResultNames() {
        let gen = generation
        let targets = nodes.flatMap { $0.children ?? [$0] }.filter { $0.entry.isDirectory || $0.entry.isPackage }
        guard !targets.isEmpty else { return }
        let entries = targets.map(\.entry)
        Task { [weak self] in
            let localized = await FileEntry.localizedNames(entries)
            guard let self, isShowingResults, gen == generation, !inlineRename.isEditing else { return }
            let selection = selectedURLs
            let expanded = nodes.filter { outlineView.isItemExpanded($0) }
            var changed = false
            for (node, pair) in zip(targets, zip(entries, localized)) where node.entry == pair.0 && pair.0 != pair.1 {
                node.entry = pair.1
                changed = true
            }
            guard changed else { return }
            listing.sort { nodes in
                if case .matched = results.tally { sort(&nodes) }
            }
            reloadList()
            for node in expanded { outlineView.expandItem(node) }
            pushContent()
            restoreSelection(selection)
            delegate?.browserSelectionDidChange(self)
        }
    }

    /// Replaces the list with a message while results are being computed, or in place of results there can't be.
    func showMessage(symbol: String, title: String, message: String = "", button: (String, () -> Void)? = nil) {
        noteNavigationContextChanged()
        activeView?.cancelRename()
        enterResults()
        loading.showResults(loaded: false)
        cancelMetadataReads()
        listing.clear()
        results.tally = .summary("")
        reloadList()
        pushContent()
        emptyState.show(symbol: symbol, title: title, message: message, button: button)
        delegate?.browserContentDidChange(self)
    }

    private func enterResults() {
        closeAccountBrowser()
        if !isShowingResults {
            watching.stop()
            expandedNodes.removeAllObjects()
            cancelPendingActions()
            inlineRename.dropHeldListing()
            results.enter(iconSize: iconSize)
            ordering.enterResults()
            folderOptions?.refresh()
            installActiveView()
            syncSortDescriptor()
            columnFit.reset()
            results.makeRoomForWhere(in: outlineView)
            fitNameColumn()
            clearFilter()
        }
    }

    func leaveResults() {
        ordering.leaveResults()
        if let size = results.leave() { setIconSize(size, remember: false) }
        if folderSettingsChangedInResults, let directory {
            folderSettingsChangedInResults = false
            restoreFolderPresentation(at: directory, showing: false)
        }
        folderOptions?.refresh()
        installActiveView()
        columnFit.reset()
        results.restoreColumns(in: outlineView)
        fitNameColumn()
        syncSortDescriptor()
    }
}
