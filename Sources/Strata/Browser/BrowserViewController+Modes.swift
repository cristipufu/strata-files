import AppKit
import Quartz

/// List, icons, columns, gallery and disk usage: the other presentations are child view controllers fed the same rows.
extension BrowserViewController {
    @objc func showViewOptions(_ sender: Any?) { services.viewOptions.show(for: self) }

    var effectiveMode: BrowserViewMode { accountBrowser != nil ? .list : (isShowingResults ? results.mode : mode) }

    func supportsMode(_ mode: BrowserViewMode) -> Bool { accountBrowser == nil && (!isShowingResults || PaneResults.supports(mode)) }

    var activeView: FileCollectionController? {
        guard isViewLoaded else { return nil }
        return presentations.controller(for: effectiveMode, in: self)
    }

    /// The view that should have keyboard focus.
    var focusView: NSView { accountBrowser?.table ?? activeView?.focusView ?? outlineView }

    /// A tab can be on show in its side while the side itself is detached from the window.
    @discardableResult
    func focus(in window: NSWindow?) -> Bool {
        guard let window, isOnShow(), viewIfLoaded?.window === window else { return false }
        let target = focusView
        guard target.window === window else { return false }
        return window.makeFirstResponder(target)
    }

    /// The view is back in the window: restores what leaving it cleared (Gallery's preview of its selection).
    func reattached() {
        activeView?.reattached()
        fitVisibleListColumns()
    }

    /// Where new folders and pastes go: the focused column in column view, otherwise the current folder.
    var targetDirectory: URL? {
        guard !isShowingResults else { return nil }
        if effectiveMode == .columns, let active = columnController?.activeDirectory { return active }
        return directory
    }

    /// A selected folder in Columns is already open on the right even while its parent keeps focus.
    var displayedDirectory: URL? {
        guard !isShowingResults else { return nil }
        if effectiveMode == .columns, let shown = columnController?.location { return shown }
        return directory
    }

    @objc func setViewMode(_ sender: Any?) {
        let picked: BrowserViewMode? = if let group = sender as? NSToolbarItemGroup {
            BrowserViewMode.ordered.indices.contains(group.selectedIndex) ? BrowserViewMode.ordered[group.selectedIndex] : nil
        } else {
            BrowserViewMode(rawValue: (sender as? NSMenuItem)?.tag ?? 0)
        }
        guard let mode = picked else { return }
        setMode(mode)
    }

    /// Reopening a saved presentation restores the map without requesting recursive measurements.
    func restoreMode(_ saved: BrowserViewMode) {
        applyMode(saved, remember: false, requestsDiskSizes: false)
    }

    func setMode(_ newMode: BrowserViewMode, remember: Bool = true) {
        applyMode(newMode, remember: remember, requestsDiskSizes: newMode == .treemap)
    }

    private func applyMode(_ newMode: BrowserViewMode, remember: Bool, requestsDiskSizes: Bool) {
        guard supportsMode(newMode) else { return }
        if !remember, directory == nil, !isShowingResults { initialMode = newMode }
        let retrying = requestsDiskSizes && sizer.retryDiskUsageFailures()
        let requestChanged = requestedDiskUsage != requestsDiskSizes
        if effectiveMode == .treemap, newMode != .treemap || (requestChanged && !requestsDiskSizes) {
            sizer.keepOnly([], askedBy: .diskUsage)
        }
        requestedDiskUsage = requestsDiskSizes
        guard newMode != effectiveMode else {
            if requestChanged || retrying { pushContent() }
            return
        }
        invalidateSelectionDecisions()
        let revision = navigationRevision
        columnController?.cancelPendingRename()
        let selection = selectedURLs
        if isShowingResults { results.chooseMode(newMode) }
        else {
            setStoredMode(newMode)
            if remember {
                if hasCustomFolderPresentation { rememberFolderPresentation() }
                else { preferences.viewMode = newMode.rawValue }
                folderOptions?.refresh()
            }
        }
        // Restoring a tab records its mode before the tab has a view to attach it to.
        guard isViewLoaded else { return }
        installActiveView()
        updateListGrouping()
        if !applyHeldListing() { pushContent() }
        guard navigationRevision == revision, effectiveMode == newMode else { return }
        restoreSelection(selection, scroll: true)
        focus(in: view.window)
        delegate?.browserVisibleFoldersDidChange(self)
        delegate?.browserSelectionDidChange(self)
    }

    /// ⌘+: bigger icons in Icons; in List and Columns, bigger names (Settings ▸ Appearance ▸ Text size, every window).
    @objc func biggerIcons(_ sender: Any?) {
        guard effectiveMode == .grid else { return stepTextSize(1) }
        grid.setIconSize(min(256, grid.iconSize * 1.25), animated: true)
        setIconSize(Double(grid.iconSize))
    }

    @objc func smallerIcons(_ sender: Any?) {
        guard effectiveMode == .grid else { return stepTextSize(-1) }
        grid.setIconSize(max(32, grid.iconSize / 1.25), animated: true)
        setIconSize(Double(grid.iconSize))
    }

    /// Past either end of the sizes names may be shown at there's nothing to do, and nothing is saved.
    private func stepTextSize(_ delta: Double) {
        let currentSize = preferences.nameTextSize
        let size = Prefs.clampedNameTextSize(currentSize + delta)
        guard size != currentSize else { return Sounds.beep() }
        preferences.nameTextSize = size
    }

    /// Shows the active presentation's view on top of the list (the list's scroll view hides).
    func installActiveView() {
        guard isViewLoaded else { return }
        presentations.install(effectiveMode, in: self)
        pruneExpandedWatches()
        if effectiveMode == .list {
            listNamesChanged()
            for node in visibleExpandedFolders { loadChildren(of: node) }
            fitVisibleListColumns()
        } else {
            columnFit.pause()
        }
    }

    /// Hands the current rows (sorted, filtered, with match highlights) to the active presentation.
    func pushContent(animated: Bool = false, refreshedListing: Bool = false) {
        guard let active = activeView else { return }
        let directory = isShowingResults ? nil : directory
        guard isShowingResults || directory != nil else { return }
        let shown = (isLoadingFolder ? [] : visibleRows).flatMap { $0.groupTitle == nil ? [$0] : $0.children ?? [] }
        var matches: [URL: [Int]] = [:]
        for node in shown where !node.matchIndices.isEmpty { matches[node.url] = node.matchIndices }
        var details: FileCollectionDetails?
        if isShowingResults {
            var groups: [FilePathKey: String] = [:]
            for group in visibleRows where group.groupTitle != nil {
                let title = [group.groupTitle, group.groupDetail].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
                for child in group.children ?? [] { groups[child.entry.fileViewKey] = title }
            }
            details = FileCollectionDetails(groups: groups, copies: services.copies)
        }
        let content = FileCollectionContent(grouping: activeGrouping, complete: !isLoadingFolder && !loading.hasPartialListing,
                                            directory: directory, entries: shown.map(\.entry), matches: matches, details: details,
                                            refreshedListing: refreshedListing)
        let diskSizeReader: (@MainActor (FileEntry) -> DiskSizeMeasurement)?
        if directory == nil || directory.map(services.copies.contains) == true || directory.flatMap(ArchiveCache.archive(containing:)) != nil {
            diskSizeReader = nil
        } else {
            diskSizeReader = { [weak self] entry in self?.diskSize(entry) ?? .unavailable }
        }
        let metadata = FileCollectionMetadata(
            ordered: { [weak self] a, b in
                self?.ordered(a, b) ?? (a.displayName.localizedStandardCompare(b.displayName) == .orderedAscending)
            },
            canMeasure: { [weak self] entry in self?.canMeasure(entry) ?? false },
            size: { [weak self] entry in
                guard let self else { return nil }
                guard entry.isDirectory else { return entry.size }
                return showsSize(entry) ? folderSize(entry.url, request: true)?.bytes : 0
            },
            sortedBy: ordering.snapshot,
            diskSize: diskSizeReader)
        active.apply(content, metadata: metadata, animated: animated)
    }

    private func diskSize(_ entry: FileEntry) -> DiskSizeMeasurement {
        if !entry.isDirectory || entry.isSymlink {
            return entry.allocatedSize.map(DiskSizeMeasurement.measured) ?? .unavailable
        }
        // Disk Usage is asking: with the index off it measures. A folder you excluded stays out of it.
        guard canMeasure(entry), !services.index.isExcludedByChoice(entry.url) else { return .unavailable }
        guard let size = folderSize(entry.url, request: true, askedBy: .diskUsage) else {
            if sizer.diskUsageFailed(entry.url) { return .notRequested }
            return services.index.isOn || requestedDiskUsage || sizer.isPending(entry.url) ? .measuring : .notRequested
        }
        guard let bytes = size.allocatedBytes else { return .unavailable }
        return size.allocationComplete ? .measured(bytes) : .partial(bytes)
    }

    // MARK: - Lazily created presentations

    var grid: GridViewController { presentations.grid(in: self) }
    var columns: ColumnBrowserViewController { presentations.columns(in: self) }
    var gallery: GalleryViewController { presentations.gallery(in: self) }
    var treemap: TreemapViewController { presentations.treemap(in: self) }

    /// Reuses the list's measurements and privacy checks; links and disks are never walked for icon info.
    func iconFolderSizeText(_ entry: FileEntry) -> String? {
        guard entry.isFolder else { return nil }
        guard showsSize(entry) else { return "—" }
        return folderSize(entry.url, request: true).map { Format.bytes($0.bytes) } ?? "…"
    }
}

extension BrowserViewController: FileCollectionViewDelegate {
    func fileView(_ view: NSViewController, open entries: [FileEntry]) {
        openEntries(entries)
    }

    func fileView(_ view: NSViewController, openInNewTab folder: URL) -> Bool {
        openInNewTab(folder, from: view)
    }

    func openInNewTab(_ folder: URL, from source: NSViewController?) -> Bool {
        guard preferences.tabsInPanes, let delegate else { return false }
        // A slow folder can still show the previous rows. Consume the gesture so it can't open a stale row normally.
        guard source === activeView, isOnShow(), !isLoadingFolder else { return true }
        delegate.browser(self, openInNewTab: folder)
        return true
    }

    func fileViewDoubleClickedBackground(_ view: NSViewController) -> Bool {
        view === activeView && backgroundDoubleClicked()
    }

    func backgroundDoubleClicked() -> Bool {
        guard preferences.doubleClickBackgroundOpensParent, !isShowingResults, let delegate else { return false }
        return delegate.browserOpenEnclosingFolder(self)
    }

    func fileView(_ view: NSViewController, selectionDidChange urls: [URL]) {
        guard view === activeView else { return }
        if !isApplyingListing, loading.hasPartialListing || filtering.matching != nil,
           Set(urls.map(\.fileViewKey)) != appliedSelection { pending.cancel() }
        selectionDidChange()
    }

    func contextMenu(for view: NSViewController, background: Bool) -> NSMenu? {
        guard view === activeView, isOnShow(), !isLoadingFolder else { return nil }
        return makeContextMenu(background: background)
    }

    func fileView(_ view: NSViewController, springLoad folder: URL, drag: Int) {
        springLoad(folder, drag: drag)
    }

    func fileView(_ view: NSViewController, canSpringLoad folder: URL, during info: NSDraggingInfo) -> Bool {
        SpringLoader.canOpen(folder, browsing: targetDirectory, during: info)
    }

    func fileView(_ view: NSViewController, drop urls: [URL], onto folder: URL?, info: NSDraggingInfo) -> Bool {
        guard let target = folder ?? targetDirectory else { return false }
        return acceptFileDrop(urls, into: target, info: info)
    }

    func fileView(_ view: NSViewController, handle key: FileViewKey) -> Bool {
        handle(key)
    }

    /// The same keys in every view: typing filters, Return renames (or opens), Space previews, Esc clears the filter.
    /// False when the key isn't the pane's to handle.
    func handle(_ key: FileViewKey) -> Bool {
        let typed = filtering.typed
        switch key {
        case .type(let text):
            setFilter(typed + text)
        case .backspace:
            guard !typed.isEmpty else { return false }
            setFilter(String(typed.dropLast()))
        case .escape:
            guard !typed.isEmpty else { return false }
            setFilter("")
        case .returnKey:
            guard !isLoadingFolder else { return true }
            // Disk Usage can't rename in place, so Return opens there.
            filtering.finish()
            if filter.isEmpty && !preferences.returnOpens && effectiveMode != .treemap { renameSelection(nil) } else { openSelection(nil) }
        case .space:
            if !typed.isEmpty { setFilter(typed + " ") }
            else if !isLoadingFolder { toggleQuickLook(nil) }
        case .heldSpace:
            if !typed.isEmpty { setFilter(typed + " ") }
        case .tab:
            return onTab?() ?? false
        }
        return true
    }

    func fileView(_ view: NSViewController, rename entry: FileEntry, to name: String) {
        renameItem(entry.url, to: name, confirm: confirmRename)
    }

    func fileView(_ view: NSViewController, renameClicked url: URL) {
        renameClicked(url)
    }
}
