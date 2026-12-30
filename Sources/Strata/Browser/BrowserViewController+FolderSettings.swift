import AppKit

extension BrowserViewController {
    var canCustomizeFolderPresentation: Bool {
        !isShowingResults && loadError == nil && directory.map(canSaveFolderView(at:)) == true
    }

    var canRememberFolderPresentation: Bool {
        isLoaded && canCustomizeFolderPresentation
    }

    var hasCustomFolderPresentation: Bool {
        pendingFolderPresentation != nil || directory.flatMap(services.folderViews.stored(for:)) != nil
    }

    private func canSaveFolderView(at folder: URL) -> Bool {
        folder.isFileURL && !services.copies.contains(folder) && !ArchiveCache.contains(folder)
    }

    var iconSizeForViewOptions: Double {
        if isShowingResults { return iconSize }
        if let pendingFolderPresentation { return pendingFolderPresentation.iconSize }
        guard let directory, canSaveFolderView(at: directory) else { return preferences.gridIconSize }
        return services.folderViews.presentation(for: directory).iconSize
    }

    var folderPresentation: FolderPresentation {
        FolderPresentation(mode: mode, sort: ordering.choice ?? services.folderViews.defaults.sort, iconSize: iconSize, grouping: grouping, tabularDigits: tabularDigits)
    }

    func rememberFolderPresentation() {
        guard canCustomizeFolderPresentation, let directory else { return }
        if !isLoaded { pendingFolderPresentation = folderPresentation }
        else if canRememberFolderPresentation { services.folderViews.save(folderPresentation, for: directory) }
    }

    func customizeFolderPresentation(_ update: (inout FolderPresentation) -> Void) {
        guard canCustomizeFolderPresentation else { return }
        var value = folderPresentation
        update(&value)
        let regroup = grouping != value.grouping
        grouping = value.grouping
        setTabularDigits(value.tabularDigits, showing: true)
        if value.iconSize != iconSize { setIconSize(value.iconSize, remember: false) }
        if value.mode != mode { setMode(value.mode, remember: false) }
        if ordering.choice != value.sort { applySort(value.sort.key, ascending: value.sort.ascending, remember: false) }
        updateListGrouping()
        if regroup { pushContent() }
        rememberFolderPresentation()
        folderOptions?.refresh()
    }

    func restoreFolderPresentation(at folder: URL, showing: Bool) {
        let canRemember = canSaveFolderView(at: folder)
        var saved = canRemember ? services.folderViews.presentation(for: folder) : services.folderViews.defaults
        let previousGrouping = grouping
        grouping = canRemember ? saved.grouping : .none
        setTabularDigits(canRemember && saved.tabularDigits, showing: showing)
        if let initialMode { saved.mode = initialMode }
        if let initialSort { saved.sort = initialSort }
        setIconSize(saved.iconSize, remember: false)
        if showing {
            if saved.mode != mode { restoreMode(saved.mode) }
            if ordering.choice != saved.sort { applySort(saved.sort.key, ascending: saved.sort.ascending, remember: false) }
            updateListGrouping()
            if grouping != previousGrouping { pushContent() }
        } else {
            setStoredMode(saved.mode)
            ordering.choose(saved.sort, remember: false)
            syncSortDescriptor()
            installActiveView()
        }
        folderOptions?.refresh()
    }

    private func setTabularDigits(_ enabled: Bool, showing: Bool) {
        guard tabularDigits != enabled else { return }
        tabularDigits = enabled
        refreshListTypography()
        if showing, effectiveMode == .list { refreshVisibleListRows() }
    }

    @objc func folderViewSettingsChanged(_ notification: Notification) {
        guard let directory else { return }
        if let key = notification.userInfo?["folderKey"] as? String, key != services.folderViews.key(for: directory) { return }
        if isShowingResults { folderSettingsChangedInResults = true; return }
        guard canRememberFolderPresentation else { return }
        initialMode = nil; initialSort = nil
        restoreFolderPresentation(at: directory, showing: true)
    }

    func setIconSize(_ size: Double, remember: Bool = true) {
        let range = FolderPresentation.iconSizeRange
        let size = size.isFinite ? min(max(size, range.lowerBound), range.upperBound) : services.folderViews.defaults.iconSize
        setStoredIconSize(size)
        gridController?.setIconSize(CGFloat(size), animated: false)
        if remember, !isShowingResults {
            if hasCustomFolderPresentation { rememberFolderPresentation() }
            else { preferences.gridIconSize = size }
            folderOptions?.refresh()
        }
    }
}
