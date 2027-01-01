import AppKit
import StrataIndex
import StrataModel
import StrataSupport
import StrataTheme

extension BrowserViewController {
    // MARK: - Actions

    @objc func openSelection(_ sender: Any?) {
        if sender as? NSOutlineView === outlineView, !FileNode.isFile(outlineView.item(atRow: outlineView.clickedRow)) { return }
        open(selectedEntries)
    }

    func open(_ entries: [FileEntry],
              applicationForFile: @escaping @Sendable (URL) -> URL? = FileApplications.defaultApplication,
              batchOpener: @escaping @MainActor ([URL], URL) -> Void = FileApplications.open,
              fileOpener: @escaping @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) }) {
        guard !entries.isEmpty else { return }
        let files = entries.filter { !$0.isFolder }
        let folder = entries.first(where: \.isFolder)?.url
        let canPresent = currentPresentation()
        let launch: (FileOpenPlan) -> Void = { [weak self] plan in
            guard let self else { return }
            for request in plan.requests {
                guard canPresent() else { return }
                if let app = request.application {
                    batchOpener(request.urls, app)
                } else if let url = request.urls.first {
                    fileOpener(url)
                }
            }
            if canPresent(), let folder = plan.folder {
                delegate?.browser(self, navigateTo: folder)
            }
        }
        fetches.afterFetching(files.map(\.url), whileCurrent: canPresent) { [weak self] in
            guard let self else { return }
            // Only an archive opened on its own is browsed as a folder.
            if entries.count == 1, let file = files.first, opensAsFolder(file) { return browseArchive(file.url) }
            if files.count <= 1, files.allSatisfy({ $0.isListed && !$0.isAlias }) {
                return launch(FileOpenPlan(requests: files.map { .init(urls: [$0.url], application: nil) }, folder: folder))
            }
            fetches.afterReading({ FileOpenPlan.read(files, folder: folder, applicationForFile: applicationForFile) }, launch)
        }
    }

    func open(_ urls: [URL], withApplicationAt app: URL,
              opener: @escaping FileApplications.Opener = FileApplications.openReportingFailure) {
        guard !urls.isEmpty else { return }
        let canPresent = currentPresentation()
        fetches.afterFetching(urls, whileCurrent: canPresent) { [weak self] in
            guard let self else { return }
            let request = fetches.actionRevision
            opener(urls, app) { [weak self] error in
                guard let self, canPresent(), fetches.actionRevision == request,
                      let window = viewIfLoaded?.window, window.isVisible, window.attachedSheet == nil else { return }
                FileAlerts.reportOpenFailure(error, for: urls, in: window)
            }
        }
    }

    @objc func moveToTrash(_ sender: Any?) {
        let urls = selectedURLs
        // A server has no Trash: deleting there asks first.
        if !urls.isEmpty, serverKind != nil { return serverCommands.delete(urls) }
        guard !urls.isEmpty, !isInsideArchive else { return }
        // In the Trash, ⌘⌫ puts things back (Finder does the same). Trashing what's already in a Trash again would lose
        // where it came from.
        if urls.allSatisfy(Trash.contains) { return putBack(sender) }
        localCommands.trash(urls)
    }

    @objc func duplicate(_ sender: Any?) {
        let urls = selectedURLs
        // The menus are off in the Trash and in archives opened as folders; this also covers ⌘K.
        guard !urls.isEmpty, !isShowingTrash, !isInsideArchive else { return }
        localCommands.duplicate(urls)
    }

    /// Selects `urls` once the folder shows them (after the reload a change brings).
    func selectWhenShown(_ urls: [URL]) {
        pending.selection = urls
        refresh()
    }

    @objc func newFolder(_ sender: Any?) {
        if let directory = targetDirectory, services.remote.copies.server(containing: directory) != nil, !isShowingResults { return serverCommands.newFolder(in: directory) }
        guard let directory = targetDirectory, !isShowingTrash, !isInsideArchive else { return }
        localCommands.newFolder(in: directory)
    }

    @objc func newFolderWithSelection(_ sender: Any?) {
        if let captured = (sender as? NSMenuItem)?.representedObject as? SelectionTarget, !captured.matches(self) { return }
        guard PaneCommandAvailability.answer(for: StrataCommand.newFolderWithSelection.action, represented: nil, in: self).isEnabled else { return }
        localCommands.group(selectedEntries) { [weak self] folder in
            self?.nameSelectionFolder(folder)
        }
    }

    private func nameSelectionFolder(_ folder: SelectionFolder) {
        let url = folder.url
        if !filter.isEmpty { clearFilter() }
        renameWhenShown(url, in: url.deletingLastPathComponent()) { [weak self] typed in
            guard let self, isOnShow(), typed != url.lastPathComponent,
                  let name = BrowserRename.newName(typed, refuse: { [weak self] alert in
                      guard let self, let window = commandWindow else { return }
                      services.windows.sheet(alert, window) { _ in }
                  }) else { return }
            localCommands.name(folder, as: name)
        }
    }

    @objc func newFolderInside(_ sender: Any?) {
        if let captured = (sender as? NSMenuItem)?.representedObject as? SelectionTarget, !captured.matches(self) { return }
        guard PaneCommandAvailability.answer(for: #selector(newFolderInside(_:)), represented: nil, in: self).isEnabled,
              let folder = NewFolderInside.destination(in: selectedEntries) else { return }
        localCommands.newFolderInside.begin(in: folder, present: services.windows.sheet)
    }

    /// File ▸ New File: an empty "untitled.txt" (the extension is in Settings ▸ General), selected and being renamed.
    @objc func newFile(_ sender: Any?) {
        if let directory = targetDirectory, services.remote.copies.server(containing: directory) != nil, !isShowingResults { return serverCommands.newFile(in: directory) }
        guard let directory = targetDirectory, !isShowingTrash, !isInsideArchive else { return }
        localCommands.newFile(in: directory)
    }

    /// An item just made in `directory`: selected, and renamed once it's shown.
    func renameWhenShown(_ url: URL, in directory: URL) {
        renameWhenShown(url, in: directory, commit: nil)
    }

    private func renameWhenShown(_ url: URL, in directory: URL, commit: ((String) -> Void)?) {
        guard !isShowingResults, !isLoadingFolder else { return }
        if effectiveMode == .columns, Self.key(directory) != self.directory.map(Self.key) {
            columns.renameWhenShown(url, in: directory, commit: commit)
            return
        }
        if Self.key(directory) != self.directory.map(Self.key) {
            guard effectiveMode == .list, let node = node(for: directory), outlineView.isItemExpanded(node) else { return }
        }
        pending.renameWhenShown(url, commit: commit)
        refresh()
    }

    /// Navigation and failed reads must not leave a selection or rename waiting for an unrelated later listing.
    func cancelPendingActions() {
        pendingFolderPresentation = nil
        noteNavigationContextChanged()
        inlineRename.dropHeldListing()
        cancelInlineRename()
        presentations.cached.forEach { $0.cancelRename() }
        fetches.cancelSelection()
        pending.cancel()
        columnController?.cancelPendingRename()
        serverCommands.leaveFolder()
    }

    func cancelInlineRename() {
        guard let node = inlineRename.cancel() else { return }
        let row = outlineView.row(forItem: node), column = outlineView.column(withIdentifier: .name)
        guard row >= 0, column >= 0,
              let cell = outlineView.view(atColumn: column, row: row, makeIfNecessary: false) as? NameCellView else { return }
        cell.updateName(node.entry.listName(showingExtension: preferences.showListNameExtensions))
    }

    func stopObservingChanges() {
        preferences.notifications.removeObserver(self)
        services.clipboard.notifications.removeObserver(self)
        NotificationCenter.default.removeObserver(self)
    }

    func stopBackgroundWork() {
        stopObservingChanges()
        springLoader.cancel()
        columnFit.close()
        folderOptions?.detach(self)
        cancelPendingActions()
        closeAccountBrowser(restorePresentation: false)
        requestedDiskUsage = false
        treemapController?.onCalculateSizes = nil
        filtering.cancel()
        resorting.cancel()
        expandedWatches.removeAll()
        watching.stop()
        loading.invalidate()
        sizer.onUpdate = nil
        mediaInfo.onUpdate = nil
        cancelMetadataReads()
        columnController?.stopBackgroundWork()
        galleryController?.stopBackgroundWork()
    }

    @objc func renameSelection(_ sender: Any?) {
        if selectedEntries.count > 1 { return renameItems() }
        guard selectedEntries.count == 1, let url = selectedURLs.first else { return }
        beginRename(url)
    }

    /// A second, slower click on the name of the only selected item (Finder's click to rename): renamed in place
    /// wherever File ▸ Rename is allowed (not in an archive opened as a folder, Disk Usage or a folder still loading).
    func renameClicked(_ url: URL) {
        let rename = NSMenuItem(title: "", action: #selector(renameSelection(_:)), keyEquivalent: "")
        guard selectedURLs.count == 1, validateMenuItem(rename) else { return }
        beginRename(url)
    }

    /// Rename N Items…: a rule for all of them, previewed live, applied as one undoable step.
    private func renameItems() {
        let urls = selectedURLs
        guard urls.count > 1, !isInsideArchive, !isOnServer, !isLoadingFolder else { return }
        let revision = navigationRevision
        let base = targetDirectory ?? directory ?? urls[0].deletingLastPathComponent()
        let controller = BatchRenameController(urls: urls, baseFolder: base, undo: undoManager,
                                               copies: services.copies, history: services.transfers.history)
        controller.onApplied = { [weak self] results in
            guard let self, navigationRevision == revision, !results.isEmpty else { return }
            selectWhenShown(results)
        }
        presentAsSheet(controller)
    }

    /// "Rename", or "Rename 3 Items…" for several, like Finder.
    var renameTitle: String {
        let count = selectedEntries.count
        return count > 1 ? String(localized: "Rename \(count) Items…", comment: "plural")
                         : String(localized: "Rename", comment: "Menu command: rename the selected item")
    }

    /// View ▸ Sort By: the same orders as the list's column headers, for every view. Tags follow `sortMenuKeys`.
    static let sortMenuKeys: [(key: NSUserInterfaceItemIdentifier, ascending: Bool)] = [
        (.name, true), (.kind, true), (.modified, false), (.created, false), (.size, false), (.tags, true), (.cloud, true),
    ]

    @objc func sortBy(_ sender: NSMenuItem) {
        guard Self.sortMenuKeys.indices.contains(sender.tag) else { return }
        let choice = Self.sortMenuKeys[sender.tag]
        // Like Finder, picking the current order again keeps its direction.
        if outlineView.sortDescriptors.first?.key == choice.key.rawValue { return }
        outlineView.sortDescriptors = [NSSortDescriptor(key: choice.key.rawValue, ascending: choice.ascending)]
    }

    @objc func copy(_ sender: Any?) {
        clipboardCommands.copy(selectedURLs)
    }

    @objc func cut(_ sender: Any?) {
        clipboardCommands.cut(selectedURLs)
    }

    @objc func paste(_ sender: Any?) {
        guard !isInsideArchive || isOnServer, let directory = targetDirectory else { return }
        clipboardCommands.paste(into: directory, forceMove: false)
    }

    @objc func pasteAndMove(_ sender: Any?) {
        guard !isInsideArchive || isOnServer, let directory = targetDirectory else { return }
        clipboardCommands.paste(into: directory, forceMove: true)
    }

    @objc func copyPath(_ sender: Any?) {
        if let captured = (sender as? NSMenuItem)?.representedObject as? SelectionTarget, !captured.matches(self) { return }
        let here = (effectiveMode == .columns ? columns.activeDirectory : nil) ?? directory
        let selection = selectedURLs
        clipboardCommands.copyPaths(selection.isEmpty ? [here].compactMap { $0 } : selection)
    }

    func canCopyPathsForTerminal(_ urls: [URL]) -> Bool {
        !urls.isEmpty && urls.allSatisfy { $0.isFileURL && !isReadOnlyCopy($0) }
    }

    @objc func copyPathForTerminal(_ sender: Any?) {
        if let captured = (sender as? NSMenuItem)?.representedObject as? SelectionTarget, !captured.matches(self) { return }
        let urls = selectedURLs
        guard canCopyPathsForTerminal(urls) else { return }
        let arguments = urls.map { ShellQuote.quoteIfNeeded($0.path) }
        services.clipboard.copyText(arguments.joined(separator: " "))
    }

    /// Adds the selected folders (or, with nothing selected, this folder) to the sidebar's favorites.
    @objc func addToSidebar(_ sender: Any?) {
        let folders = selectedEntries.filter(\.isFolder).map(\.url)
        // A temporary copy of an archive's contents doesn't belong in the sidebar.
        let chosen = (folders.isEmpty ? [directory].compactMap { $0 } : folders).filter { !isReadOnlyCopy($0) }
        let preferences = preferences, places = services.places
        Task { await Places.addFavorites(chosen, preferences: preferences, checks: places) }
    }

    @objc func addToShelf(_ sender: Any?) {
        ShelfPanel.shared.add(selectedURLs)
    }

    /// Shows the system share picker (AirDrop, Messages, Mail, …) for the selection, pointing at the first selected item.
    @objc func share(_ sender: Any?) {
        let urls = selectedURLs
        guard !urls.isEmpty else { return }
        let (rect, edge) = selectionAnchor()
        NSSharingServicePicker(items: urls).show(relativeTo: rect, of: view, preferredEdge: edge)
    }

    /// The selection's tags in a popover with suggestions (Finder's Tags…).
    @objc func editTags(_ sender: Any?) {
        let urls = selectedURLs
        guard !urls.isEmpty, selectedEntries.allSatisfy({ TagStore.canTag($0, copies: services.copies) }) else { return }
        let (rect, _) = selectionAnchor()
        TagEditorController(urls: urls, undo: undoManager, tags: services.tags).show(relativeTo: rect, of: view)
    }

    /// Where to point a popover about the selection: the first selected item on screen (not under the toolbar), or
    /// the top middle of the folder when none is. The edge says which way the popover should open.
    private func selectionAnchor() -> (rect: NSRect, edge: NSRectEdge) {
        let area = view.safeAreaRect
        if let window = view.window {
            let anchor = selectedURLs.prefix(200).lazy.compactMap { [self] url -> NSRect? in
                guard let screenRect = iconScreenRect(for: url) else { return nil }
                let rect = view.convert(window.convertFromScreen(screenRect), from: nil).intersection(area)
                return rect.isEmpty ? nil : rect
            }.first
            if let anchor { return (anchor, .maxY) }
        }
        return (NSRect(x: area.midX, y: area.maxY - 8, width: 1, height: 1), .minY)
    }

    /// Where an item's icon is on screen, when it's visible: for Quick Look's zoom and to point the share picker at it.
    func iconScreenRect(for url: URL) -> NSRect? {
        if let activeView { return activeView.screenRect(for: url) }
        guard let node = node(for: url), let window = view.window else { return nil }
        let row = outlineView.row(forItem: node)
        guard row >= 0 else { return nil }
        let cell = outlineView.frameOfCell(atColumn: outlineView.column(withIdentifier: .name), row: row)
        let side = NameCellView.iconSide
        let iconRect = NSRect(x: cell.minX + 1, y: cell.midY - side / 2, width: side, height: side)
        guard outlineView.visibleRect.intersects(iconRect) else { return nil }
        return window.convertToScreen(outlineView.convert(iconRect, to: nil))
    }

    @objc func showInFinder(_ sender: Any?) {
        // Inside an archive opened as a folder, Finder shows the archive (not Strata's copy in its caches).
        if isInsideArchive { return showArchiveInFinder(sender) }
        let target = selectedURLs.first?.deletingLastPathComponent() ?? directory
        guard let target else { return }
        // Finder, not the default file viewer (which may be Strata itself); the system keeps it at this path.
        let finder = URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app", isDirectory: true)
        NSWorkspace.shared.open([target], withApplicationAt: finder, configuration: NSWorkspace.OpenConfiguration())
    }

    @objc func openInTerminal(_ sender: Any?) {
        // A Compose project's folder on this Mac, not the copy Strata keeps of its containers.
        if openStackInTerminal() { return }
        // In a container's files: a shell in the container. On an SFTP server: a shell there.
        if openTerminalInContainer() || openTerminalOnServer() { return }
        let selected = selectedEntries
        let folder = selected.count == 1 && selected[0].isFolder ? selected[0].url : targetDirectory
        guard let folder else { return }
        let preferences = preferences
        Task {
            guard let terminal = await preferences.terminalApp() else { return }
            NSWorkspace.shared.open([folder], withApplicationAt: terminal, configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil)
        }
    }

    @objc func toggleHiddenFiles(_ sender: Any?) {
        preferences.showHidden.toggle()
    }

    @objc func toggleDimIgnoredFiles(_ sender: Any?) {
        preferences.dimsIgnoredFiles.toggle()
    }

    @objc func toggleFoldersFirst(_ sender: Any?) {
        preferences.foldersFirst.toggle()
    }

    @objc func prefsChanged() {
        // A folder takes its order from the incoming read. Results have no read to update the outline.
        if isShowingResults { resortAfterMetadata() }
        else { refresh() }
    }

    @objc func alternatingRowsChanged() {
        ThemeRowView.updateAlternatingRows(in: outlineView, enabled: preferences.alternatingRows)
        columnController?.updateAlternatingRows()
    }

    @objc func listNamesChanged() {
        guard isViewLoaded, effectiveMode == .list else { return }
        let column = outlineView.column(withIdentifier: .name)
        guard column >= 0 else { return }
        outlineView.enumerateAvailableRowViews { rowView, row in
            guard let node = self.outlineView.item(atRow: row) as? FileNode, node.groupTitle == nil,
                  let cell = rowView.existingCell(at: column) as? NameCellView else { return }
            cell.updateName(node.entry.listName(showingExtension: self.preferences.showListNameExtensions))
        }
    }

    /// Density or text size changed: every view takes the new row height and font (nothing is read again).
    @objc func appearanceChanged() {
        refreshListTypography()
        outlineView.rowHeight = FileViewStyle.listHeight(for: preferences)
        refreshVisibleListRows()
        columnController?.restyle()
        if let gridController { gridController.restyle() }
        galleryController?.refreshVisibleItems()
    }

    @objc func viewOptionsChanged() {
        let size = iconSizeForViewOptions
        setStoredIconSize(size)
        guard let gridController else { return }
        gridController.showsItemInfo = preferences.iconViewOptions.showsInfo
        gridController.setIconSize(CGFloat(size), animated: false)
        gridController.refreshVisibleItems(reconfigure: true)
    }

    /// Index totals moved: refresh visible sizes (and the order, when sorting by size).
    @objc func indexChanged(_ notification: Notification? = nil) {
        let changes = notification?.userInfo?[FileIndex.changesKey] as? IndexChanges ?? .all
        if sizer.hasPending {
            if !services.index.isOn {
                sizer.keepOnly([], askedBy: .inspector)
                if !requestedDiskUsage { sizer.keepOnly([], askedBy: .diskUsage) }
            }
            sizer.cancel { [index = services.index] url in !index.isOn || index.folderSizeLookup(url) != .unindexed }
        }
        if !isShowingResults {
            if let directory, !changes.affects(directory.path) { return }
        }
        // Folder sizes come from the index; a file's is its own.
        let column = outlineView.column(withIdentifier: .size)
        let visible = outlineView.rows(in: outlineView.visibleRect)
        let folders = IndexSet((visible.location..<NSMaxRange(visible)).filter { row in
            guard let node = outlineView.item(atRow: row) as? FileNode, node.entry.isDirectory else { return false }
            return changes.affects(node.url.path)
        })
        let affectsInspected = selectionAffected(by: changes)
        if isShowingResults {
            let checksAll = effectiveMode != .list || ordering.choice?.key == .size
            let affectsOther = checksAll
                ? nodes.contains { $0.entry.isDirectory && changes.affects($0.url.path) }
                : affectsInspected
            guard !folders.isEmpty || affectsOther else { return }
        }
        if column >= 0, !folders.isEmpty {
            outlineView.reloadData(forRowIndexes: inlineRename.except(folders, in: outlineView), columnIndexes: [column])
        }
        if ordering.choice?.key == .size { scheduleResort() }
        if effectiveMode == .treemap { pushContent(animated: true) }
        if effectiveMode == .grid { gridController?.refreshVisibleItems(reconfigure: true) }
        if affectsInspected {
            delegate?.browserContentDidChange(self)
        }
    }

    private func selectionAffected(by changes: IndexChanges) -> Bool {
        if activeView == nil {
            let rows = outlineView.selectedRowIndexes
            if rows.isEmpty { return !isShowingResults && directory != nil }
            if rows.count > 128 { return !isShowingResults }
            return rows.contains { row in
                guard let node = outlineView.item(atRow: row) as? FileNode, node.groupTitle == nil else { return false }
                return changes.affects(node.url.path)
            }
        }
        let selected = selectedEntries
        if selected.isEmpty { return !isShowingResults && directory != nil }
        if selected.count > 128 { return !isShowingResults }
        return selected.contains { changes.affects($0.url.path) }
    }

    private var showsVolumeSpace: Bool {
        guard !isShowingResults, let view = viewIfLoaded, let window = view.window else { return false }
        return window.isVisible && window.occlusionState.contains(.visible) && !view.isHiddenOrHasHiddenAncestor
    }

    @objc func capacityMountsChanged() {
        if loading.space.needsMountUpdate { refreshVolumeSpaceIfVisible() }
    }

    func refreshVolumeSpaceIfVisible() {
        guard showsVolumeSpace else { loading.space.cancelReads(); return }
        loading.space.refresh { [weak self] in self?.footerDidChange() }
    }

    func requestVolumeSpaceDetails() {
        guard showsVolumeSpace else { return }
        loading.space.requestDetails { [weak self] in self?.footerDidChange() }
    }

    func footerDidChange() {
        delegate?.browserStatusDidChange(self)
    }

    /// Status arrived or changed: redraw visible rows (badges and ignored-dimming).
    @objc func gitStatusChanged(_ notification: Notification) {
        guard let root = notification.userInfo?["root"] as? URL, let directory,
              directory.path == root.path || directory.path.hasPrefix(root.path + "/") else { return }
        reloadVisibleCells(reconfigure: false)
    }

    @objc func dimsIgnoredFilesChanged() { reloadVisibleCells(reconfigure: false) }

    /// Git was turned on or off: badges and dimming are drawn again, and the shown folder's repository is looked for.
    @objc func gitIntegrationChanged() {
        reloadVisibleCells(reconfigure: false)
        guard let folder = watching.folder else { return }
        watching.observeRepository(of: folder, in: services.git, isCurrent: { [weak self] in self?.directory == folder })
    }

    /// Reads the shown folder's tags again (Finder may have changed them while Strata was in the background).
    func rereadTags() {
        guard let directory, !isShowingResults else { return }
        services.tags.invalidate(directory)
        services.tags.load(nodes.map(\.entry))
        services.cloud.load(paths: nodes.map(\.entry.locationKey), in: directory)
    }

    @objc func tagsChanged() {
        reloadVisibleCells()
        if ordering.choice?.key == .tags { scheduleResort() }
    }

    @objc func cloudStatusChanged(_ notification: Notification) {
        var sortChanged = ordering.choice?.key == .cloud
        if let changes = CloudStore.Changes(notification) {
            let mediaSort = ordering.choice?.key.isMedia == true
            for path in changes.availability {
                guard let entry = listing.node(forKey: FilePathKey(path))?.entry else { continue }
                if services.cloud.awaitsDownload(path) {
                    mediaInfo.invalidate(entry)
                    if mediaSort { sortChanged = true }
                } else if mediaSort { mediaInfo.request(entry) }
            }
        }
        reloadVisibleCells()
        if sortChanged { scheduleResort() }
    }

    /// Items' own icons arrived (an app's, a package's, a special folder's): rows drawn with their kind's draw them.
    @objc func iconsLoaded(_ notification: Notification) {
        guard let paths = notification.userInfo?["paths"] as? Set<String> else { return }
        presentations.decorationsChanged(showing: effectiveMode)
        switch effectiveMode {
        case .list:
            let column = outlineView.column(withIdentifier: .name)
            guard column >= 0 else { return }
            let visible = outlineView.rows(in: outlineView.visibleRect)
            for row in visible.location..<NSMaxRange(visible) {
                guard let node = outlineView.item(atRow: row) as? FileNode, paths.contains(node.url.path),
                      let cell = outlineView.view(atColumn: column, row: row, makeIfNecessary: false) as? NSTableCellView else { continue }
                let image = services.thumbnails.icon(for: node.entry)
                if let name = cell as? NameCellView { name.updateIcon(image) }
                else if cell.imageView?.image !== image { cell.imageView?.image = image }
            }
        case .grid: gridController?.refreshVisibleItems(reconfigure: true, paths: paths)
        case .columns: columnController?.refreshVisibleRows(paths: paths)
        case .gallery: galleryController?.refreshVisibleItems(reconfigure: true, paths: paths)
        case .treemap: break
        }
    }

    /// Every view mode's visible items configured again (icons, badges, thumbnails).
    func reloadVisibleCells(reconfigure: Bool = true) {
        presentations.decorationsChanged(showing: effectiveMode)
        switch effectiveMode {
        case .list: refreshVisibleListRows()
        case .grid: gridController?.refreshVisibleItems(reconfigure: reconfigure)
        case .columns: columnController?.refreshVisibleRows()
        case .gallery: galleryController?.refreshVisibleItems(reconfigure: reconfigure)
        case .treemap: break
        }
    }

    @objc func clipboardChanged() { refreshVisibleListRows() }

    func refreshVisibleListRows() {
        let visible = outlineView.rows(in: outlineView.visibleRect)
        guard visible.length > 0 else { return }
        let rows = IndexSet(integersIn: visible.location..<NSMaxRange(visible))
        outlineView.reloadData(forRowIndexes: inlineRename.except(rows, in: outlineView),
                               columnIndexes: IndexSet(integersIn: 0..<outlineView.numberOfColumns))
    }


    /// Copies and moves go through the transfer queue: progress, pause, conflicts asked up front, undo.
    func transfer(_ urls: [URL], into target: URL, move: Bool) {
        transfer(urls, into: target, move: move, expected: nil)
    }

    func transfer(_ urls: [URL], into target: URL, move: Bool, expected: TransferSelection?) {
        if services.remote.copies.contains(target) { return serverCommands.copy(urls, into: target, move: move) }
        localCommands.transfer(urls, into: target, move: move, expected: expected)
    }

    func performAsync(_ body: @escaping () async throws -> Void) {
        commandWork = Task { [weak self] in
            do { try await body() } catch { self?.presentFileError(error) }
        }
    }

    func presentFileError(_ error: Error) {
        guard let window = view.window else { return }
        services.windows.sheet(NSAlert(error: error), window) { _ in }
        refresh()
    }

    // MARK: - Rename

    /// Set while a rename waits for its confirmation: from the call of `confirm` until it answers or is dropped.
    var renameConfirmationPending: Bool { renameConfirmationsWaiting > 0 }

    func renameItem(_ url: URL, to newName: String, confirm: BrowserRename.Confirmation = BrowserRename.confirm) {
        guard isOnShow() else { return }
        guard let identity = FileIdentity.read(url.path) else { return }
        let revision = navigationRevision
        let waiting = RenameConfirmationWait(self)
        confirm(url, newName, view.window) { [weak self] name in
            waiting.end()
            guard let self, navigationRevision == revision, name != url.lastPathComponent else { return }
            guard FileIdentity.read(url.path) == identity else { return }
            if services.remote.copies.contains(url) { return serverCommands.rename(url, to: name) }
            let files = services.files
            let undo = undoManager
            performAsync { [weak self] in
                let renamed = try await files.rename(url, to: name, undo: undo)
                guard let self, navigationRevision == revision else { return }
                pending.selection = [renamed]
                refresh()
            }
        }
    }

    func beginRename(_ url: URL, commit: ((String) -> Void)? = nil) {
        // An archive opened as a folder isn't changed (a server's files are, through the server).
        let remoteCopies = services.remote.copies
        guard !isReadOnlyCopy(url) || (remoteCopies.contains(url) && RemoteCopies.remotePath(of: url, top: remoteCopies.server(containing: url)?.top ?? url) != "/") else { return }
        if let activeView {
            activeView.beginRename(rowURL(url), commit: commit)
            return
        }
        guard let node = node(for: url) else { return }
        let row = outlineView.row(forItem: node)
        let column = outlineView.column(withIdentifier: .name)
        guard row >= 0, column >= 0 else { return }
        outlineView.selectRowIndexes([row], byExtendingSelection: false)
        outlineView.scrollRowToVisible(row)
        guard let cell = outlineView.view(atColumn: column, row: row, makeIfNecessary: true) as? NSTableCellView,
              let field = cell.textField else { return }
        inlineRename.begin(node, in: field, delegate: self, window: view.window, commit: commit)
    }
}

/// A rename's wait for its confirmation, held only by the confirmation's answer: answering, or dropping the answer
/// unanswered, ends it once.
@MainActor private final class RenameConfirmationWait {
    private weak var browser: BrowserViewController?

    init(_ browser: BrowserViewController) {
        self.browser = browser
        browser.renameConfirmationsWaiting += 1
    }

    func end() {
        browser?.renameConfirmationsWaiting -= 1
        browser = nil
    }

    isolated deinit { end() }
}
