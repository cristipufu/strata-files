import AppKit

protocol BrowserViewControllerDelegate: AnyObject {
    func browser(_ browser: BrowserViewController, navigateTo url: URL)
    func browserShowInspector(_ browser: BrowserViewController)
    func browserSelectionDidChange(_ browser: BrowserViewController)
    func browserContentDidChange(_ browser: BrowserViewController)
    func browserWillReload(_ browser: BrowserViewController)
    func browserVisibleFoldersDidChange(_ browser: BrowserViewController)
    func browserStatusDidChange(_ browser: BrowserViewController)
    /// Column view moved deeper without changing the browser's folder.
    func browser(_ browser: BrowserViewController, columnLocationChanged url: URL)
    /// The browser, asked to show `asked`, has listed `folder` for the first time since: `asked` itself, or where a
    /// link or alias to a folder led.
    func browser(_ browser: BrowserViewController, landedAt folder: URL, asked: URL)
    /// A drag rested on `url` long enough to spring it open; `drag` is the drag's sequence number.
    func browser(_ browser: BrowserViewController, springLoadTo url: URL, drag: Int)
    /// An archive opened as a folder is ready: show its copy (if this pane is still the one you're using).
    func browser(_ browser: BrowserViewController, showArchiveCopy folder: URL)
    /// An archive is being unpacked to browse (nil when done); `stop` cancels it.
    func browser(_ browser: BrowserViewController, openingArchive archive: URL?, stop: (() -> Void)?)
    func browser(_ browser: BrowserViewController, reveal url: URL)
    func browserOpenEnclosingFolder(_ browser: BrowserViewController) -> Bool
    /// ⌘-double-click on a folder, with tabs in panes: show it in a new tab of this browser's pane.
    func browser(_ browser: BrowserViewController, openInNewTab folder: URL)
}

extension BrowserViewControllerDelegate {
    func browserWillReload(_ browser: BrowserViewController) {}
    func browserVisibleFoldersDidChange(_ browser: BrowserViewController) {}
    func browser(_ browser: BrowserViewController, openInNewTab folder: URL) {}
}

extension NSUserInterfaceItemIdentifier {
    static let name = Self("name")
    static let modified = Self("modified")
    static let created = Self("created")
    static let added = Self("added")
    static let dimensions = Self("dimensions")
    static let width = Self("width")
    static let height = Self("height")
    static let duration = Self("duration")
    static let fileExtension = Self("extension")
    static let size = Self("size")
    static let kind = Self("kind")
    static let tags = Self("tags")
    static let cloud = Self("cloud")
    static let location = Self("location")
    static let nameCell = Self("NameCell")
    static let textCell = Self("TextCell")
    static let cloudCell = Self("CloudCell")
    static let groupCell = Self("GroupCell")
}

/// A temporary browser can show a folder during a drag. Only the original pane can own its transfers.
protocol BrowserDropPreview: AnyObject {
    func receiver(for drag: Int, from browser: BrowserViewController) -> BrowserViewController?
    func open(_ folder: URL, drag: Int, from browser: BrowserViewController)
    func browserLeft(_ browser: BrowserViewController)
}

final class BrowserViewController: NSViewController {
    let services: BrowserServices
    var preferences: Prefs { services.preferences }
    private(set) lazy var listTypography = FileViewTypography(preferences: preferences)
    func refreshListTypography() { listTypography = FileViewTypography(preferences: preferences) }
    let loading: BrowserLoading
    var directoryReads: DirectoryReadSession { loading.reads }

    init(services: BrowserServices, previewing drag: (any BrowserDropPreview)? = nil,
         makeOutline: @MainActor (CopyProviders) -> FileOutlineView = FileOutlineView.init(copies:)) {
        self.services = services
        isDropPreview = drag != nil
        tabFileDrag = drag
        cloudCommands = CloudCommands(cloud: services.cloud, home: services.homeFolder)
        mode = BrowserViewMode(rawValue: services.preferences.viewMode) ?? .list
        iconSize = services.preferences.gridIconSize
        loading = BrowserLoading(reader: services.directories, volumeSpace: services.volumeSpace)
        mediaInfo = MediaInfoLoader(copies: services.copies, cloud: services.cloud, reader: services.mediaReader)
        outlineView = makeOutline(services.copies)
        sizer = FolderSizer(reader: services.folderSizes)
        super.init(nibName: nil, bundle: nil)
        emptyState.isHidden = true
        // These settings change the listing itself, including in a restored tab without a view.
        preferences.notifications.addObserver(self, selector: #selector(prefsChanged), name: .prefsChanged, object: nil)
        preferences.notifications.addObserver(self, selector: #selector(folderViewSettingsChanged(_:)), name: .folderViewSettingsChanged, object: preferences)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    weak var delegate: BrowserViewControllerDelegate?
    var applicationFolders = ApplicationsFolders.standard
    var directory: URL? { loading.directory }
    var loadError: Error? { loading.error }
    var isLoaded: Bool { loading.isLoaded }
    /// Tab in any view; the window switches panes in dual-pane mode (true) or lets focus move on (false).
    var onTab: (() -> Bool)?
    /// Until the first listing is applied, even a completed read can leave the previous folder's rows on screen.
    var isLoadingFolder: Bool { directory != nil && !isShowingResults && !isLoaded }
    override func viewDidLayout() {
        super.viewDidLayout()
        layoutListColumns()
    }

    var filter: String { listing.filter }
    private(set) lazy var filtering = BrowserFiltering(listing: listing, canPublish: { [weak self] in
        guard let self else { return false }
        return isViewLoaded && !isLoadingFolder && !inlineRename.isEditing
    }) { [weak self] in self?.showFilter($0, preservingSelection: $1) }
    var volumeSpace: VolumeSpace? { loading.space.value }

    let outlineView: FileOutlineView
    private let scrollView = NSScrollView()
    let emptyState = EmptyStateView()
    private let filterPill = FilterPill()
    var currentFolderEntry: () -> FileEntry? = { nil }
    var requestedDiskUsage = false
    let sizer: FolderSizer
    let mediaInfo: MediaInfoLoader

    let columnFit = ListColumnFit()
    let listing = BrowserListing()
    var nodes: [FileNode] { listing.nodes }
    var rows: [FileNode] { listing.rows }
    var generation: Int { directoryReads.generation }
    private(set) lazy var fetches = PaneFetches(services: services, revision: { [weak self] in self?.navigationRevision },
                                                window: { [weak self] in self?.viewIfLoaded?.window })
    /// Bumped whenever this pane changes folder, column location or results context.
    private(set) var accountBrowser: ObjectAccountBrowser?
    private var accountProfile: RemoteServer?
    private var lastAccountPage: (server: RemoteServer, position: BucketPagePosition)?
    var objectActions: ObjectActions?
    var cancelEditorPreparation: (() -> Void)?
    private(set) var navigationRevision = 0
    private(set) var visibilityRevision = 0
    private(set) var selectionRevision = 0
    let cloudCommands: CloudCommands
    let actionSession = CustomActionSession()
    let fileDrops = PendingFileDrops()
    let isDropPreview: Bool
    weak var tabFileDrag: (any BrowserDropPreview)?
    weak var compressionSheet: CompressionController?

    func tabWillHide() {
        tabFileDrag?.browserLeft(self)
        columnFit.pause()
        visibilityRevision += 1
        cancelSelectionActions()
    }

    /// A different view can inherit the same URLs without sending a selection change.
    func invalidateSelectionDecisions() {
        selectionRevision += 1
        if pending.rename != nil { pending.cancel() }
        cancelSelectionActions()
    }

    private func cancelSelectionActions() {
        let sheet = compressionSheet
        compressionSheet = nil
        actionSession.cancel()
        localCommands.newFolderInside.cancel()
        localCommands.cancelGrouping(afterReload: columnController?.isRestoringSelection == true)
        serverCommands.cancelDeletionCheck()
        sheet?.cancelOperation(nil)
    }

    func selectionDidChange() {
        if !isApplyingListing { invalidateSelectionDecisions() }
        delegate?.browserSelectionDidChange(self)
        prefetchSelection()
        controlledSystemPreview?.reloadData()
    }
    /// The latest asynchronous file or server command started by this pane.
    var commandWork: Task<Void, Never>?
    private(set) lazy var serverCommands = ServerCommands(context: self)
    private(set) lazy var clipboardCommands = ClipboardCommands(context: self)
    private(set) lazy var localCommands = LocalFileCommands(context: self, files: services.files)

    let watching = BrowserWatching()
    private(set) lazy var expandedWatches = FolderWatchers(budget: services.expandedFolderBudget, directories: applicationFolders)
    let expandedNodes = NSHashTable<FileNode>.weakObjects()
    private(set) lazy var ordering = BrowserOrdering(
        choice: .init(key: SortKey(rawValue: preferences.sortColumn) ?? .name, ascending: preferences.sortAscending),
        foldersFirst: { [weak self] in self?.preferences.foldersFirst ?? true },
        metadata: .init(folderSize: { [weak self] in self?.shownFolderSize($0) },
                        childFolderSizes: { [weak self] in self?.childFolderSizes($0) ?? [:] },
                        media: { [weak self] in self?.mediaInfo.cached($0) },
                        requestMedia: { [weak self] in self?.mediaInfo.request($0) },
                        tags: { [tags = services.tags] in tags.cachedTags(for: $0).map(\.name) },
                        cloud: { [cloud = services.cloud] in cloud.status(for: $0) }))
    let pending = BrowserPendingActions()
    var isApplyingListing = false {
        willSet {
            // Icons and Gallery coalesce selection reports. Deliver a pending click before restoring
            // the listing, and its restored selection before it could be mistaken for another click.
            guard newValue != isApplyingListing else { return }
            activeView?.flushPendingSelection()
        }
    }
    var appliedSelection: Set<FilePathKey> = []
    /// Opens the folder row a drag rests on (only rows still on screen).
    private(set) lazy var springLoader = SpringLoader(view: outlineView, frame: { [weak self] folder in
        guard let self, let node = node(for: folder) else { return nil }
        let row = outlineView.row(forItem: node)
        return row >= 0 ? outlineView.rect(ofRow: row) : nil
    }, open: { [weak self] folder, drag in
        guard let self, node(for: folder) != nil else { return }
        springLoad(folder, drag: drag)
    })
    let inlineRename = BrowserRenaming()
    /// How a name typed in place is confirmed before it's used.
    var confirmRename: BrowserRename.Confirmation = BrowserRename.confirm
    /// Renames waiting for their confirmation (`RenameConfirmationWait` counts them).
    var renameConfirmationsWaiting = 0
    /// Whether this pane is on show in its window: a tab in the background keeps working but decides and presents
    /// nothing. Its window sets it; a browser without one is always on show.
    var isOnShow: () -> Bool = { true }
    /// The window this pane belongs to, also while it is a tab in the background.
    var owningWindow: () -> NSWindow? = { nil }
    var refreshResults: () -> Void = {}
    private(set) lazy var resorting = BrowserResorting { [weak self] in self?.resortAfterMetadata() }
    /// The folders whose sizes arrived since the window last heard of any, and the one telling that is under way.
    private var sizesArrived: Set<FilePathKey> = []
    private var sizeNotification: LatestUpdate<Void>?
    /// Showing search results or Recents instead of a folder's contents.
    var isShowingResults: Bool { ordering.isShowingResults }
    let results = PaneResults()
    /// How the folder is presented; results keep their own presentation choice.
    private(set) var mode: BrowserViewMode
    private(set) var iconSize: Double
    var initialMode: BrowserViewMode?
    var initialSort: BrowserOrdering.Choice?
    var grouping: FolderGrouping = .none
    let listSections = ListSections()
    var pendingFolderPresentation: FolderPresentation?
    var folderSettingsChangedInResults = false
    weak var folderOptions: FolderViewOptions?
    let presentations = BrowserPresentations()
    var gridController: GridViewController? { presentations.gridController }
    var columnController: ColumnBrowserViewController? { presentations.columnController }
    var treemapController: TreemapViewController? { presentations.treemapController }
    var galleryController: GalleryViewController? { presentations.galleryController }

    func setStoredMode(_ newMode: BrowserViewMode) {
        if newMode != .treemap { requestedDiskUsage = false }
        mode = newMode
    }
    func setStoredIconSize(_ size: Double) { iconSize = size }
    var outlineScrollView: NSScrollView { scrollView }
    /// Rows after filtering (what the views show) and all rows of the folder.
    var visibleRows: [FileNode] { rows }
    var allRows: [FileNode] { nodes }
    func openEntries(_ entries: [FileEntry]) { open(entries) }
    func contextMenu() -> NSMenu { makeContextMenu() }

    isolated deinit {
        stopObservingChanges()
        services.previews.invalidate(owner: self)
    }

    // MARK: - View

    override func loadView() {
        let root = NSView()
        configureOutline()
        scrollView.documentView = outlineView
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        ThemeStyle.bind(scrollView, to: .content)
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        emptyState.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(scrollView)
        root.addSubview(emptyState)
        root.addSubview(filterPill)
        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: root.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            emptyState.leadingAnchor.constraint(equalTo: root.safeAreaLayoutGuide.leadingAnchor),
            emptyState.trailingAnchor.constraint(equalTo: root.safeAreaLayoutGuide.trailingAnchor),
            emptyState.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor),
            emptyState.bottomAnchor.constraint(equalTo: root.safeAreaLayoutGuide.bottomAnchor),
            filterPill.centerXAnchor.constraint(equalTo: root.safeAreaLayoutGuide.centerXAnchor),
            filterPill.bottomAnchor.constraint(equalTo: root.safeAreaLayoutGuide.bottomAnchor, constant: -14),
        ])
        view = root

        sizer.onUpdate = { [weak self] url in self?.folderSizeArrived(url) }
        mediaInfo.onUpdate = { [weak self] entry in self?.mediaInfoArrived(entry) }
        installActiveView()
        preferences.notifications.addObserver(self, selector: #selector(alternatingRowsChanged), name: .alternatingRowsChanged, object: preferences)
        preferences.notifications.addObserver(self, selector: #selector(listNamesChanged), name: .listNamesChanged, object: preferences)
        preferences.notifications.addObserver(self, selector: #selector(fitColumnWidthsChanged), name: .fitColumnWidthsChanged, object: preferences)
        preferences.notifications.addObserver(self, selector: #selector(appearanceChanged), name: .appearanceChanged, object: nil)
        preferences.notifications.addObserver(self, selector: #selector(listColumnsChanged), name: .listColumnsChanged, object: nil)
        preferences.notifications.addObserver(self, selector: #selector(viewOptionsChanged), name: .viewOptionsChanged, object: nil)
        services.clipboard.notifications.addObserver(self, selector: #selector(clipboardChanged), name: .clipboardChanged, object: services.clipboard)
        NotificationCenter.default.addObserver(self, selector: #selector(serverFilesChanged(_:)), name: ServerCommands.FolderChange.notification, object: services.transfers)
        NotificationCenter.default.addObserver(self, selector: #selector(capacityMountsChanged), name: VolumeCapacityCache.mountsChanged, object: services.volumeSpace)
        NotificationCenter.default.addObserver(self, selector: #selector(indexChanged), name: .indexDidChange, object: services.index)
        NotificationCenter.default.addObserver(self, selector: #selector(gitStatusChanged), name: .gitStatusDidChange, object: services.git)
        preferences.notifications.addObserver(self, selector: #selector(dimsIgnoredFilesChanged), name: .dimsIgnoredFilesChanged, object: preferences)
        NotificationCenter.default.addObserver(self, selector: #selector(gitIntegrationChanged), name: .gitIntegrationDidChange, object: services.git)
        NotificationCenter.default.addObserver(self, selector: #selector(tagsChanged), name: .tagsChanged, object: services.tags)
        NotificationCenter.default.addObserver(self, selector: #selector(containerFilesFetched(_:)), name: .containerFilesFetched, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(containersChanged), name: .containersChanged, object: services.containerStore)
        NotificationCenter.default.addObserver(self, selector: #selector(tagsChanged), name: .tagsLoaded, object: services.tags)
        NotificationCenter.default.addObserver(self, selector: #selector(tagsChanged), name: .tagCatalogChanged, object: services.tags.catalog)
        NotificationCenter.default.addObserver(self, selector: #selector(iconsLoaded(_:)), name: .iconsLoaded, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(cloudStatusChanged(_:)), name: .cloudStatusChanged, object: services.cloud)
        showCurrentListing()
    }

    // A restored tab can have a partial or complete listing before it first needs a view.
    private func showCurrentListing() {
        guard accountBrowser == nil else { return }
        guard isLoaded else {
            if isLoadingFolder, effectiveMode == .columns { pushContent() }
            return
        }
        let current = generation
        let wasApplying = isApplyingListing
        isApplyingListing = true
        defer { isApplyingListing = wasApplying }
        guard generation == current else { return }
        // Sizes, tags and other cached metadata may have arrived before the view began observing them.
        if ordering.choice != nil, ordering.snapshot == nil { listing.sort(using: sort) }
        reloadList()
        guard generation == current else { return }
        pushContent()
        guard generation == current else { return }
        restoreListingSelection(pending.selection ?? [], scroll: true)
        guard generation == current else { return }
        updateEmptyState()
        filtering.resumeDeferredMatch(preservingSelection: false)
    }

    private func configureOutline() {
        setUpOutlineView()
        addColumns()
        outlineView.headerView?.menu = columnsMenu()
        applyColumnVisibility(fitName: false)
        syncSortDescriptor()
        wireOutlineKeys()
    }

    /// A list that selects several items, takes and gives drags, and opens on double-click.
    private func setUpOutlineView() {
        let ov = outlineView
        ov.style = .inset
        ov.rowHeight = FileViewStyle.listHeight(for: preferences)
        ov.intercellSpacing = NSSize(width: 10, height: 0)
        ov.allowsMultipleSelection = true
        ov.allowsEmptySelection = true
        ov.allowsColumnReordering = true
        ov.allowsColumnResizing = true
        ov.allowsTypeSelect = false
        ov.indentationPerLevel = 16
        ov.autoresizesOutlineColumn = false
        ov.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        ov.focusRingType = .none
        ThemeStyle.bind(ov, to: .content)
        ov.dataSource = self
        ov.delegate = self
        ov.target = self
        ov.doubleAction = #selector(openSelection(_:))
        ov.registerForDraggedTypes(FileDrop.types)
        ov.setDraggingSourceOperationMask(FileDrop.sourceOperations(local: true), forLocal: true)
        ov.setDraggingSourceOperationMask(FileDrop.sourceOperations(local: false), forLocal: false)
        ov.draggingDestinationFeedbackStyle = .regular
    }

    /// Name, then each list column, then Where (shown with results).
    private func addColumns() {
        let ov = outlineView
        addColumn(.name, String(localized: "Name"), width: 340, min: 160, ascending: true)
        for column in ListColumn.allCases {
            addColumn(NSUserInterfaceItemIdentifier(column.rawValue), column.title, width: column.preferredWidth,
                      min: column.minWidth, ascending: column.ascending, alignment: column.alignment)
            if let symbol = column.headerSymbol { showSymbol(symbol, titled: column.title, inHeaderOf: column) }
        }
        addColumn(.location, String(localized: "Where"), width: 220, min: 100, ascending: true)
        ov.tableColumn(withIdentifier: .location)?.isHidden = true
        ov.outlineTableColumn = ov.tableColumns.first
        for column in ov.tableColumns {
            ThemeStyle.bind(column)
        }
    }

    private func showSymbol(_ name: String, titled title: String, inHeaderOf column: ListColumn) {
        guard let column = outlineView.tableColumn(withIdentifier: .init(column.rawValue)),
              let image = NSImage(systemSymbolName: name, accessibilityDescription: title)?
                .withSymbolConfiguration(.init(pointSize: 11, weight: .regular)) else { return }
        let attachment = NSTextAttachment()
        attachment.image = image
        let header = NSMutableAttributedString(attachment: attachment)
        let centered = NSMutableParagraphStyle()
        centered.alignment = .center
        header.addAttributes([.paragraphStyle: centered, .foregroundColor: NSColor.headerTextColor], range: NSRange(location: 0, length: header.length))
        column.headerCell.attributedStringValue = header
        column.headerToolTip = title
    }

    /// Right-click the column titles to show or hide a column (Name always shows; Where comes with results).
    private func columnsMenu() -> NSMenu {
        let columnsMenu = NSMenu()
        for id in Self.optionalColumns {
            guard let column = ListColumn(rawValue: id.rawValue) else { continue }
            let item = NSMenuItem(title: column.title, action: #selector(toggleListColumn(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = id.rawValue
            columnsMenu.addItem(item)
        }
        return columnsMenu
    }

    /// Typing, Backspace, Escape, Return, Space, a click on a name, the context menu and drags' end.
    private func wireOutlineKeys() {
        let ov = outlineView
        ov.onType = { [weak self] text in _ = self?.handle(.type(text)) }
        ov.onBackspace = { [weak self] in self?.handle(.backspace) ?? false }
        ov.onEscape = { [weak self] in self?.handle(.escape) ?? false }
        ov.onReturn = { [weak self] in _ = self?.handle(.returnKey) }
        ov.onBackgroundDoubleClick = { [weak self] in self?.backgroundDoubleClicked() ?? false }
        ov.onCommandDoubleClick = { [weak self] row in
            guard let self, let node = outlineView.item(atRow: row) as? FileNode, FileNode.isFile(node), node.entry.isFolder else { return false }
            return openInNewTab(node.entry.url, from: nil)
        }
        ov.onNameClick = { [weak self] row in
            guard let self, let node = outlineView.item(atRow: row) as? FileNode, node.groupTitle == nil else { return }
            renameClicked(node.url)
        }
        ov.onSpace = { [weak self] key in _ = self?.handle(key) }
        ov.contextMenu = { [weak self] background in self?.makeContextMenu(background: background) }
        ov.onDragEnd = { [weak self] in self?.springLoader.cancel() }
    }

    /// The list columns that can be shown or hidden, in the order of the menu on their titles.
    private static var optionalColumns: [NSUserInterfaceItemIdentifier] { ListColumn.allCases.map { .init($0.rawValue) } }

    @objc private func toggleListColumn(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        preferences.hiddenListColumns.formSymmetricDifference([id])
    }

    @objc private func listColumnsChanged() { applyColumnVisibility(fitName: true) }

    /// Shows the columns you haven't hidden (and ticks them in the menu on the titles); Name takes up the difference
    /// (before the list is laid out, the window's first layout does that).
    private func applyColumnVisibility(fitName: Bool) {
        let hidden = preferences.hiddenListColumns, showedCloud = showsCloudColumn
        for id in Self.optionalColumns {
            outlineView.tableColumn(withIdentifier: id)?.isHidden = hidden.contains(id.rawValue)
        }
        for item in outlineView.headerView?.menu?.items ?? [] {
            item.state = (item.representedObject as? String).map { hidden.contains($0) ? .off : .on } ?? .off
        }
        if fitName { fitNameColumn() }
        // The badges beside the names come and go with it.
        if showedCloud != showsCloudColumn { refreshVisibleListRows() }
    }

    var showsCloudColumn: Bool { outlineView.tableColumn(withIdentifier: .cloud)?.isHidden == false }

    private func addColumn(_ id: NSUserInterfaceItemIdentifier, _ title: String, width: CGFloat, min: CGFloat,
                           ascending: Bool, alignment: NSTextAlignment = .left) {
        let column = NSTableColumn(identifier: id)
        column.title = title
        column.width = width
        column.minWidth = min
        column.headerCell.alignment = alignment
        column.sortDescriptorPrototype = NSSortDescriptor(key: id.rawValue, ascending: ascending)
        outlineView.addTableColumn(column)
    }

    // MARK: - Loading

    func load(_ url: URL, selection: [URL] = []) {
        // Tags may have changed elsewhere (Finder) since they were last read here.
        services.tags.invalidate(url)
        let isNewDirectory = url != directory || isShowingResults
        let restorePresentation = url != directory || loadError != nil
        let account = services.remote.copies.account(at: url)
        if account == nil { closeAccountBrowser() }
        if isShowingResults { leaveResults() }
        loading.navigate(to: url, newFolder: isNewDirectory)
        folderOptions?.refresh()
        if restorePresentation, account == nil { restoreFolderPresentation(at: url, showing: false) }
        var watched: Task<Void, Never>?
        if isNewDirectory {
            columnFit.reset()
            cancelPendingActions()
            clearFilter()
            if !isViewLoaded { listing.clear() }
            resorting.cancel()
            cancelMetadataReads()
            // Watched before it's read, so no change made while it's read is missed.
            expandedNodes.removeAllObjects()
            expandedWatches.removeAll()
            if account == nil { watched = watch(url) }
            pending.selection = selection
        }
        if let account {
            showAccountBrowser(account, at: url, select: selection.first)
            return
        }
        // Revealing an item in the folder already showing selects it too.
        if !isNewDirectory, !selection.isEmpty { pending.selection = selection }
        reload(scrollToTop: isNewDirectory && selection.isEmpty, after: isNewDirectory ? watched : nil)
        // Keep the old rows briefly for fast reads; slow folders show a native loading state.
        if isNewDirectory {
            // Reload replaces the read, but the loading state belongs to this visit.
            let visit = navigationRevision
            // Columns needs a root table to receive typing, including when returning from results to the same folder.
            if effectiveMode == .columns { pushContent() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                guard let self, loading.isLoadingFolder, navigationRevision == visit else { return }
                showLoading()
            }
        }
    }

    private func showAccountBrowser(_ server: RemoteServer, at folder: URL, select: URL?) {
        let selection = select.flatMap { $0.deletingLastPathComponent().lexicallyStandardized == folder.lexicallyStandardized ? $0.lastPathComponent : nil }
        if let accountBrowser, accountProfile == server {
            if let selection { accountBrowser.reveal(name: selection) } else { accountBrowser.reload() }
            return
        }
        closeAccountBrowser(restorePresentation: false)
        accountProfile = server
        watching.stop()
        loading.showResults()
        listing.clear()
        reloadList()
        let files = services.remote.files
        let browser = ObjectAccountBrowser(read: { try await files.accountPage(server, prefix: $0, after: $1) },
                                          open: { try await files.openBucket($0, on: server) },
                                          navigate: { [weak self] url in
            guard let self, directory == folder, services.remote.copies.server(containing: folder)?.server == server else { return }
            delegate?.browser(self, navigateTo: url)
        })
        accountBrowser = browser
        installActiveView()
        outlineScrollView.isHidden = true
        emptyState.isHidden = true
        addChild(browser)
        let content = browser.view
        content.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: view.leadingAnchor), content.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            content.topAnchor.constraint(equalTo: view.topAnchor), content.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        if let selection { browser.reveal(name: selection) }
        else if let lastAccountPage, lastAccountPage.server == server { browser.restore(lastAccountPage.position) }
        else { browser.reload() }
        delegate?.browser(self, landedAt: folder, asked: folder)
        delegate?.browserSelectionDidChange(self)
        delegate?.browserContentDidChange(self)
    }

    func closeAccountBrowser(restorePresentation: Bool = true) {
        guard let browser = accountBrowser else { return }
        if let accountProfile { lastAccountPage = (accountProfile, browser.position) }
        accountProfile = nil
        accountBrowser = nil
        browser.cancel()
        browser.view.removeFromSuperview()
        browser.removeFromParent()
        outlineScrollView.isHidden = false
        if restorePresentation { installActiveView() }
    }

    private func showLoading() {
        listing.clear()
        reloadList()
        if listIsReady { scrollToTop() }
        pushContent()
        emptyState.show(symbol: "hourglass", title: String(localized: "Loading…"))
        delegate?.browserSelectionDidChange(self)
    }

    /// Re-reads the current folder, keeping selection, expanded folders and scroll position.
    @objc func refresh() { refresh(invalidateCopy: false) }

    func refresh(invalidateCopy: Bool) {
        guard directory != nil, !isShowingResults else { return }
        if let accountBrowser { accountBrowser.reload(); return }
        services.tags.invalidate(directory)
        // FSEvents normally keeps git status current; without it, entries changing is our cue.
        if let observation = watching.git, !observation.isWatching {
            services.git.invalidate(root: observation.repository.root)
        }
        reload(scrollToTop: false, invalidateCopy: invalidateCopy)
    }

    /// The folder's watcher saw it change: it's read again once the read under way is shown.
    func folderChanged() {
        directoryReads.folderChanged { [weak self] in self?.refresh() }
    }

    private func reload(scrollToTop: Bool, invalidateCopy: Bool = false, after watched: Task<Void, Never>? = nil) {
        guard let url = directory else { return }
        // A read of the watched folder waits for its watchers, however it was asked for.
        let watched = watched ?? (watching.folder == url ? watching.ready : nil)
        loading.reload(showHidden: preferences.showHidden, applications: applicationFolders, scrollToTop: scrollToTop,
                       invalidateCopy: invalidateCopy, sortedBy: ordering.snapshot, after: watched) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let delivery):
                receive(delivery, asked: url)
            case .failure:
                if loading.hasPartialListing {
                    cancelPendingActions()
                    emptyState.isHidden = true
                    delegate?.browserContentDidChange(self)
                } else { showLoadError() }
            }
        } refreshCapacity: { [weak self] in
            self?.refreshVolumeSpaceIfVisible()
        }
    }

    private func receive(_ delivery: BrowserLoading.Delivery, asked: URL) {
        let current = generation, folder = delivery.folder
        let changedWatch = watching.folder != folder
        if changedWatch { _ = watch(folder) }
        if changedWatch, folder != asked {
            pending.selection = pending.selection?.map { item in
                item.deletingLastPathComponent().fileViewKey == asked.fileViewKey
                    ? folder.appending(path: item.lastPathComponent) : item
            }
            if pendingFolderPresentation == nil { restoreFolderPresentation(at: folder, showing: false) }
            guard generation == current else { return }
        }
        if delivery.landed { delegate?.browser(self, landedAt: folder, asked: asked) }
        guard generation == current else { return }
        if Privacy.markAccessible(folder) { services.index.refreshConfig() }
        guard generation == current else { return }
        apply(delivery.entries, preservingState: !delivery.fromTop, fromTop: delivery.fromTop,
              sortedBy: delivery.sortedBy, complete: delivery.complete, progressive: delivery.progressive)
        // A link or alias led elsewhere. The read session owns the follow-up and waits for the new watch.
        if changedWatch, generation == current { folderChanged() }
    }

    /// Watches `folder` (both Applications folders for Applications), and finds its repository, away from the main
    /// thread: the watchers are open when the task it returns ends.
    private func watch(_ folder: URL) -> Task<Void, Never> {
        watching.watch(applicationFolders.directories(for: folder), repositoryOf: folder, in: services.git,
                       changed: { [weak self] in self?.folderChanged() },
                       poll: { [weak self] in
                           guard let self, directoryReads.task == nil, !inlineRename.isEditing else { return }
                           refresh()
                       },
                       hasUnwatchedChildren: { [weak self] in self?.hasUnwatchedExpandedFolders == true },
                       filesChanged: { [weak self] in self?.refreshChangedFiles($0) },
                       isCurrent: { [weak self] in self?.directory == folder })
    }

    /// Reconcile file edits when the last complete listing is on screen.
    func refreshChangedFiles(_ current: [FileEntry]) {
        guard directory != nil, !isShowingResults,
              directoryReads.needsReload(for: current, awaitingDisplay: inlineRename.hasHeldListing,
                                         listed: { listing.node(forKey: $0)?.entry })
        else { return }
        refresh()
    }

    /// Shows `entries`. `fromTop`: a folder just opened, shown from its top before anything it selects is scrolled to.
    /// `sortedBy`: the order `entries` were sorted in as they were read, if any; they're sorted here unless it's still
    /// the order chosen.
    func apply(_ entries: [FileEntry], preservingState: Bool, fromTop: Bool = false,
               sortedBy: BrowserOrdering.Snapshot? = nil, complete: Bool = true, progressive: Bool = false) {
        // Reloading the list would end a rename in progress, half typed.
        if inlineRename.isEditing {
            inlineRename.hold(.init(entries: entries, preservingState: preservingState, fromTop: fromTop,
                                    sortedBy: sortedBy, generation: generation, complete: complete, progressive: progressive))
            return
        }
        inlineRename.dropHeldListing()
        let appliedGeneration = generation
        let wasApplying = isApplyingListing
        isApplyingListing = true
        defer { isApplyingListing = wasApplying }
        guard generation == appliedGeneration else { return }
        initialMode = nil; initialSort = nil
        let firstListing = isLoadingFolder
        // A refresh may wait on a provider or native editing. Preserve the latest selection, not its starting one.
        let selection = pending.selection ?? (preservingState ? selectedURLs : [])
        // A typed query may first match in a later batch. Once matches have appeared, keep even a cleared selection.
        let awaitingFirstMatch = preservingState && loading.hasPartialListing && !filter.isEmpty && rows.isEmpty && pending.selection == nil
        let expanded = preservingState ? visibleExpandedFolders : []
        let viewport = progressive && preservingState && listIsReady ? TableViewport.capture(outlineView, key: listSections.viewportKey) : nil
        let presorted = sortedBy != nil && sortedBy == ordering.snapshot
        let metadataEntries = progressive && preservingState
            ? entries.filter { listing.node(forKey: $0.fileViewKey) == nil } : entries
        // Until the first match lands the outline is unfiltered. Its data source must include every new row
        // before AppKit inserts it. A match already in flight checks the listing generation before publishing.
        let deferredFilter = preservingState && !filter.isEmpty && entries.count > BrowserFiltering.matchedAwayAbove
        replaceList(with: entries, incremental: progressive && preservingState && presorted) {
            listing.replace(entries, preservingNodes: preservingState, filterSynchronously: !deferredFilter,
                            sort: presorted ? (progressive ? { _ in } : sortOpenFolders) : sort)
            loading.applied(preservingChildren: progressive && preservingState, complete: complete)
        }
        guard generation == appliedGeneration else { return }
        if let pendingFolderPresentation {
            self.pendingFolderPresentation = nil
            if canRememberFolderPresentation, let directory { services.folderViews.save(pendingFolderPresentation, for: directory) }
        }
        folderOptions?.refresh()
        guard generation == appliedGeneration else { return }
        if isViewLoaded {
            if fromTop { scrollToTop() }
            restoreExpandedFolders(expanded, progressive: progressive)
            // Every presentation needs the new rows before a reveal or a rename can find its item.
            // An open child column owns its selection, including an empty one. Replaying it in the
            // root can deselect the alias or reveal a removed column's old item by another path.
            let keepChild = preservingState && pending.selection == nil && (activeView as? ColumnBrowserViewController)?.isInAlias == true
            pushContent(animated: preservingState, refreshedListing: complete)
            guard generation == appliedGeneration else { return }
            let firstMatch = awaitingFirstMatch ? rows.first : nil
            if keepChild, firstMatch == nil {
                appliedSelection = Set(selectedURLs.map(\.fileViewKey))
            } else {
                restoreListingSelection(firstMatch.map { [$0.url] } ?? selection,
                                        scroll: firstMatch != nil || !progressive || pending.selection != nil, deferredFilter: deferredFilter)
            }
            guard generation == appliedGeneration else { return }
            restoreListViewport(viewport)
        }
        if complete, let directory { serverCommands.listingApplied(in: directory) }
        if let directory, !isShowingResults, !metadataEntries.isEmpty || !preservingState || !progressive {
            services.tags.load(metadataEntries)
            if progressive && preservingState { services.cloud.append(paths: metadataEntries.map(\.locationKey), in: directory) }
            else { services.cloud.load(paths: metadataEntries.map(\.locationKey), in: directory) }
        }
        if !deferredFilter { beginPendingRename() }
        updateEmptyState()
        guard generation == appliedGeneration else { return }
        if deferredFilter {
            filtering.refresh(preservingSelection: !awaitingFirstMatch)
        } else if firstListing {
            filtering.resumeDeferredMatch(preservingSelection: false)
        } else if !filter.isEmpty {
            filterPill.update(query: filter, matches: rows.count)
        }
        guard generation == appliedGeneration else { return }
        delegate?.browserContentDidChange(self)
        guard generation == appliedGeneration else { return }
        delegate?.browserSelectionDidChange(self)
        if complete, generation == appliedGeneration { refreshChangedFiles([]) }
    }

    private func restoreExpandedFolders(_ expanded: [FileNode], progressive: Bool) {
        for node in expanded where self.node(for: node.url) === node {
            outlineView.expandItem(node)
            if !progressive || node.children == nil {
                let requested = pending.selection?.filter { $0.deletingLastPathComponent().fileViewKey == node.url.fileViewKey } ?? []
                loadChildren(of: node, selecting: requested)
            }
        }
        pruneExpandedWatches()
    }

    private func restoreListingSelection(_ urls: [URL], scroll: Bool, deferredFilter: Bool = false) {
        let current = generation
        restoreSelection(urls, scroll: scroll)
        guard generation == current else { return }
        appliedSelection = Set(selectedURLs.map(\.fileViewKey))
        if !deferredFilter, !loading.hasPartialListing || pending.selection?.allSatisfy({ node(for: $0) != nil }) == true {
            pending.selection = nil
        }
    }

    func loadChildren(of node: FileNode, selecting requested: [URL] = [], invalidateCopy: Bool = false) {
        let watched = watchExpandedFolder(node)
        loading.loadChildren(of: node, showHidden: preferences.showHidden, applications: applicationFolders,
                             invalidateCopy: invalidateCopy, after: watched) { [weak self, weak node] entries in
            guard let self, let node, self.node(for: node.url) === node else { return }
            if inlineRename.isEditing {
                // The root listing is held until editing ends; applying it rereads the expanded folders.
                refresh()
                return
            }
            services.tags.load(entries)
            services.cloud.load(paths: entries.map(\.locationKey), in: node.url)
            let selection = selectedURLs
            // Reloading children can send native expansion and selection callbacks synchronously.
            let wasApplying = isApplyingListing
            isApplyingListing = true
            defer { isApplyingListing = wasApplying }
            listing.replaceChildren(of: node, with: entries, sort: sort)
            outlineView.reloadItem(node, reloadChildren: true)
            pruneExpandedWatches()
            if activeView == nil {
                restoreSelection(selection.isEmpty ? requested : selection)
            }
            beginPendingRename()
        }
    }

    /// The new item waiting to be renamed, once its row is shown. In a tab in the background it stays selected and
    /// no editing starts.
    private func beginPendingRename() {
        guard let rename = pending.takeRename(ifShown: { node(for: $0) != nil }), isViewLoaded, isOnShow() else { return }
        beginRename(rename.url, commit: rename.commit)
    }

    static func key(_ url: URL) -> FilePathKey { BrowserListing.key(url) }

    func node(for url: URL) -> FileNode? { listing.node(for: url) }

    /// The URL a row of this folder uses for `url`. Icons, columns and disk usage match paths exactly, and a listing
    /// reached through a symlink doesn't spell them like the folder does ("/tmp/x" lists "/private/tmp/x/a").
    func rowURL(_ url: URL) -> URL { node(for: url)?.url ?? url }

    /// Only files and links need fetching. The system panel also receives selected folders and packages as URLs.
    static func quickLookItems(_ entries: [FileEntry]) -> [URL] {
        entries.filter { !$0.isDirectory || $0.isSymlink }.map(\.url)
    }

    private func showLoadError() {
        folderOptions?.refresh()
        cancelPendingActions()
        filtering.cancel()
        cancelMetadataReads()
        inlineRename.dropHeldListing()
        expandedNodes.removeAllObjects()
        expandedWatches.removeAll()
        listing.clear()
        reloadList()
        // Icons, Columns, Gallery and Disk Usage keep their own copy of the items: clear it too.
        pushContent()
        updateEmptyState()
        delegate?.browserContentDidChange(self)
        delegate?.browserSelectionDidChange(self)
    }

    func updateEmptyState() {
        guard isViewLoaded else { return }
        if loading.hasPartialListing { emptyState.isHidden = true; return }
        if let error = loadError as NSError? {
            let posix = (error.userInfo[NSUnderlyingErrorKey] as? NSError)?.code
            if error.code == NSFileReadNoPermissionError || posix == Int(EPERM) || posix == Int(EACCES) {
                if Privacy.hasFullDiskAccess {
                    // Full Disk Access is on, so this is ordinary file permissions (another user's or the system's).
                    emptyState.show(symbol: "lock", title: String(localized: "You don’t have permission to see this folder’s contents"))
                } else {
                    emptyState.show(
                        symbol: "lock",
                        title: String(localized: "Strata Files can’t read this folder"),
                        message: String(localized: "macOS protects this location. Give Strata Files Full Disk Access to browse it."),
                        button: (String(localized: "Open Privacy Settings"), { NSWorkspace.shared.open(Privacy.settingsURL) }))
                }
            } else if error.code == NSFileReadNoSuchFileError {
                emptyState.show(symbol: "questionmark.folder", title: String(localized: "This folder no longer exists"))
            } else {
                emptyState.show(symbol: "exclamationmark.triangle", title: String(localized: "Couldn’t open this folder"), message: error.localizedDescription)
            }
        } else if isLoaded && rows.isEmpty {
            if isShowingResults && filter.isEmpty {
                emptyState.show(symbol: "magnifyingglass", title: String(localized: "No Results"))
            } else if filter.isEmpty {
                emptyState.show(symbol: "folder", title: String(localized: "Empty Folder", comment: "Shown in place of the files of a folder that has none"))
            } else {
                emptyState.show(symbol: "magnifyingglass", title: String(localized: "No Matches"),
                                message: String(localized: "Nothing here matches “\(filter)”. Press Esc to clear the filter."))
            }
        } else {
            emptyState.isHidden = true
        }
    }

    private func scrollToTop() {
        // The rows just changed: size the list to them first, so nothing pulls the old offset back.
        scrollView.layoutSubtreeIfNeeded()
        let clip = scrollView.contentView
        clip.scroll(to: NSPoint(x: 0, y: -clip.contentInsets.top))
        scrollView.reflectScrolledClipView(clip)
    }

    // MARK: - Sorting and filtering

    func sort(_ list: inout [FileNode]) { _ = ordering.sort(&list) }

    /// Rows already in order: only the folders open in them are left to sort.
    private func sortOpenFolders(_ list: inout [FileNode]) {
        for node in list {
            guard var children = node.children else { continue }
            sort(&children)
            node.children = children
        }
    }

    /// The same order feeds the native list and deeper columns.
    func ordered(_ a: FileEntry, _ b: FileEntry) -> Bool { ordering.ordered(a, b) }

    func noteNavigationContextChanged() {
        tabFileDrag?.browserLeft(self)
        fileDrops.cancel()
        cloudCommands.cancel()
        cancelSelectionActions()
        objectActions?.cancel()
        objectActions = nil
        cancelEditorPreparation?()
        cancelEditorPreparation = nil
        navigationRevision += 1
        services.previews.invalidate(owner: self)
        fetches.cancelAction()
    }

    func syncSortDescriptor() {
        guard outlineView.dataSource === self else { return }
        let descriptors = ordering.choice.map { [NSSortDescriptor(key: $0.key.rawValue, ascending: $0.ascending)] } ?? []
        guard outlineView.sortDescriptors != descriptors else { return }
        outlineView.sortDescriptors = descriptors
    }

    func setFilter(_ text: String) {
        filtering.set(text)
    }

    func clearFilter() {
        filtering.clear()
        if isViewLoaded { filterPill.update(query: "", matches: 0) }
    }

    private func showFilter(_ text: String, preservingSelection: Bool = false) {
        let appliedGeneration = generation
        // Metadata that arrived while filtered (sizes, say) orders the rows now.
        if text.isEmpty { scheduleResort() }
        let wasApplying = isApplyingListing
        if preservingSelection { isApplyingListing = true }
        defer { isApplyingListing = wasApplying }
        guard generation == appliedGeneration else { return }
        let selection = preservingSelection ? (pending.selection ?? selectedURLs) : (activeGrouping != .none ? selectedURLs : [])
        let requestedSelection = preservingSelection && pending.selection != nil
        let viewport = preservingSelection ? TableViewport.capture(outlineView, key: listSections.viewportKey) : nil
        reloadList()
        guard generation == appliedGeneration else { return }
        if !preservingSelection { selectFilterMatch(keeping: selection) }
        pruneExpandedWatches()
        if text.isEmpty {
            for node in visibleExpandedFolders where !expandedWatches.contains(node.url) { loadChildren(of: node) }
        }
        filterPill.update(query: text, matches: rows.count)
        pushContent()
        guard generation == appliedGeneration else { return }
        if preservingSelection {
            restoreListingSelection(selection, scroll: requestedSelection)
            guard generation == appliedGeneration else { return }
            beginPendingRename()
            restoreListViewport(viewport)
        } else if let activeView {
            let visibleKeys = activeGrouping != .none ? Set(rows.map { $0.entry.fileViewKey }) : []
            let kept = selection.filter { visibleKeys.contains($0.fileViewKey) }
            if !kept.isEmpty { activeView.restoreSelection(kept, scroll: false) }
            else if let first = rows.first(where: { $0.groupTitle == nil }) { activeView.restoreSelection([first.url], scroll: true) }
        }
        updateEmptyState()
        delegate?.browserContentDidChange(self)
    }

    private func selectFilterMatch(keeping selection: [URL]) {
        if listGrouping != .none {
            restoreSelection(selection)
            if outlineView.selectedRow >= 0 { return }
        }
        guard let first = (0..<outlineView.numberOfRows).first(where: { FileNode.isFile(outlineView.item(atRow: $0)) }) else { return }
        outlineView.selectRowIndexes([first], byExtendingSelection: false)
        outlineView.scrollRowToVisible(first)
    }

    // During navigation the outline can still display the previous folder under the new sort descriptor.
    private var canResortDisplayedRows: Bool { !isLoadingFolder && ordering.choice != nil }

    func scheduleResort() {
        guard canResortDisplayedRows else { return }
        resorting.schedule()
    }

    func resortAfterMetadata() {
        guard canResortDisplayedRows, filtering.typed.isEmpty else { return }
        if inlineRename.isEditing { return resorting.holdForEditing() }
        if [.tags, .cloud].contains(ordering.choice?.key) { columnController?.resortLoadedColumns() }
        let selection = selectedURLs
        var sorted = nodes
        let changedParents = ordering.sort(&sorted)
        if changedParents.isEmpty, sorted.elementsEqual(rows, by: { $0 === $1 }) { return }
        guard isViewLoaded else { return listing.reorderRoots(sorted) }
        if changedParents.isEmpty, moveListRoots(to: sorted) { return }
        let expanded = (0..<outlineView.numberOfRows).compactMap { outlineView.item(atRow: $0) as? FileNode }
            .filter { outlineView.isItemExpanded($0) }
        // Large changes and descendant orders use one reload. Cached presentations need no row animations.
        listing.reorderRoots(sorted)
        reloadList()
        for node in expanded { outlineView.expandItem(node) }
        restoreSelection(selection)
        pushContent()
    }

    func cancelMetadataReads() {
        sizeNotification?.cancel()
        sizeNotification = nil
        sizesArrived = []
        sizer.cancelPending()
        mediaInfo.cancelPending()
    }

    private func folderSizeArrived(_ url: URL) {
        if FolderSizer.cached(url) != nil { readCloudStatesAgain(afterMeasuring: url) }
        sizesArrived.insert(url.fileViewKey)
        if sizeNotification == nil {
            sizeNotification = LatestUpdate { [weak self] in self?.tellOfSizesArrived() }
        }
        sizeNotification?.send(())
        guard let node = node(for: url) else { return }
        let row = outlineView.row(forItem: node)
        let column = outlineView.column(withIdentifier: .size)
        if row >= 0, column >= 0 { outlineView.reloadData(forRowIndexes: inlineRename.except([row], in: outlineView), columnIndexes: [column]) }
        if effectiveMode == .treemap {
            let waitsForRequest = sizer.diskUsageFailed(url) || (!services.index.isOn && !requestedDiskUsage)
            treemapController?.updateFolderSize(folderSize(url), for: url, waitsForRequest: waitsForRequest)
        }
        if effectiveMode == .grid { gridController?.reloadItems([url]) }
        if ordering.choice?.key == .size { scheduleResort() }
    }

    /// Sizes can arrive by the thousand for one selection, and the Inspector goes over the whole selection each time
    /// the window hears of one. It hears once of those that arrived in a stretch, and only if it shows one of them:
    /// the folder shown, in Columns the one of the column you are in, or something selected in whichever view is
    /// showing. A folder is spelled with or without its closing slash.
    func tellOfSizesArrived() {
        guard !sizesArrived.isEmpty else { return }
        let arrived = sizesArrived
        sizesArrived.removeAll()
        let shown = [directory, targetDirectory].compactMap { $0 } + selectedURLs
        if shown.contains(where: { arrived.contains($0.fileViewKey) }) { delegate?.browserContentDidChange(self) }
    }

    /// A walk you asked for fetched what it measured: what the cloud badges say of that folder, and of what is in
    /// the folder shown, is no longer so, and is read again as after Download Now.
    private func readCloudStatesAgain(afterMeasuring url: URL) {
        if services.cloud.status(for: url)?.isPlaceholder == true { services.cloud.refresh([url.deletingLastPathComponent()]) }
        if url == directory, FolderSizer.askedSize(url) != nil { services.cloud.refresh([url]) }
    }

    private func mediaInfoArrived(_ entry: FileEntry) {
        guard let node = node(for: entry.url), node.entry == entry else { return }
        let row = outlineView.row(forItem: node)
        let columns = IndexSet(outlineView.tableColumns.indices.filter {
            let column = outlineView.tableColumns[$0]
            return !column.isHidden && ListColumn(rawValue: column.identifier.rawValue)?.isMedia == true
        })
        if row >= 0, !columns.isEmpty { outlineView.reloadData(forRowIndexes: inlineRename.except([row], in: outlineView), columnIndexes: columns) }
        if ordering.choice?.key.isMedia == true { scheduleResort() }
    }

    // MARK: - Selection

    private var selectedNodes: [FileNode] {
        guard listIsReady else { return [] }
        return outlineView.selectedRowIndexes.compactMap { outlineView.item(atRow: $0) as? FileNode }.filter { $0.groupTitle == nil }
    }

    /// The selection in whichever presentation is active.
    var selectedEntries: [FileEntry] { activeView?.selectedEntries ?? selectedNodes.map(\.entry) }
    var selectedURLs: [URL] { selectedEntries.map(\.url) }
    var itemCount: Int { nodes.count }
    var topLevelEntries: [FileEntry] { nodes.map(\.entry) }

    /// Cached size of a folder; with `request`, starts measuring it when outside the index, unknown and allowed.
    /// `asker`: who asked for this size (the Inspector, Disk Usage), so the walk fetches what is only in the cloud,
    /// and is not stopped because the index took the folder over meanwhile.
    func folderSize(_ url: URL, request: Bool = false, askedBy asker: FolderSizer.Asker? = nil) -> FolderSize? {
        if services.copies.contains(url) { return nil }
        if let entry = node(for: url)?.entry, !entry.isDirectory || entry.isSymlink || entry.isVolume { return nil }
        switch services.index.folderSizeLookup(url) {
        case .indexed(let total):
            // What the index has not read of the folder is not in its total. A size you asked for is of everything,
            // and stands until the index has read it all.
            if total.allocationComplete { FolderSizer.indexHoldsAll(of: url) }
            if sizer.hasPending { sizer.cancel(url) }
            return FolderSizer.shown(indexed: total, asked: FolderSizer.askedSize(url))
        case .pending:
            if let whole = FolderSizer.askedSize(url) { return whole }
            if sizer.hasPending { sizer.cancel(url) }
            return nil
        case .unindexed:
            let mayStart = services.index.isOn || asker == .calculateSize || (asker == .diskUsage && requestedDiskUsage)
            if let size = FolderSizer.cached(url, asked: mayStart && asker != nil) { return size }
            if request, mayStart, allowsSizeWalk(url) { sizer.request(url, askedBy: asker) }
            return nil
        }
    }

    /// The size rows sorted by size are ordered by: the one the row shows, and none where it shows none, as for a
    /// folder left until asked whose size the Inspector has measured.
    private func shownFolderSize(_ entry: FileEntry) -> Int64? {
        showsSize(entry) ? folderSize(entry.url)?.bytes : nil
    }

    /// The sizes of the folders in `folder` that the index answers for, as `folderSize` gives each: sorting by size
    /// orders rows by what they show.
    func childFolderSizes(_ folder: URL) -> [String: Int64] {
        var sizes = services.index.childFolderSizes(folder)
        for (path, asked) in FolderSizer.askedSizes(in: folder) {
            sizes[path] = sizes[path].map { FolderSizer.shown(indexed: $0, asked: asked) }
        }
        return sizes.mapValues(\.bytes)
    }

    /// The Inspector shows `urls` now. A size it asked for before, of something it shows no more, is measured no
    /// longer unless Disk Usage asks for it too.
    func inspectorShows(_ urls: Set<URL>) {
        sizer.keepOnly(urls, askedBy: .inspector)
    }

    /// Re-measures folders after Full Disk Access is granted.
    func privacyChanged() {
        refresh()
    }

    func restoreSelection(_ urls: [URL], scroll: Bool = false) {
        if let activeView { activeView.restoreSelection(urls.map(rowURL), scroll: scroll) }
        else { selectRows(urls, scroll: scroll) }
    }

    func select(_ urls: [URL], scroll: Bool = true) {
        if let activeView { activeView.select(urls.map(rowURL), scroll: scroll) }
        else { selectRows(urls, scroll: scroll) }
    }

    private func selectRows(_ urls: [URL], scroll: Bool) {
        guard listIsReady else { return }
        let indexes = IndexSet(urls.compactMap { node(for: $0) }.map { outlineView.row(forItem: $0) }.filter { $0 >= 0 })
        outlineView.selectRowIndexes(indexes, byExtendingSelection: false)
        if scroll, let first = indexes.first { outlineView.scrollRowToVisible(first) }
    }

    var footer: BrowserFooter { footer(searchSummary: "") }

    func footer(searchSummary: String) -> BrowserFooter {
        if serverCommands.isCheckingDeletion {
            return BrowserFooter(details: String(localized: "Checking…"), showsProgress: true)
        }
        if let folder = targetDirectory, serverKind != nil {
            if let change = services.transfers.remoteChange(in: folder) {
                return BrowserFooter(details: change.title + "  ·  " + change.statusText, showsProgress: true, fraction: change.fractionCompleted)
            }
            if services.remote.files.needsReload([folder]) {
                return BrowserFooter(details: String(localized: "Listing incomplete"))
            }
        }
        if accountBrowser != nil, let directory, let (server, _) = services.remote.copies.server(containing: directory) {
            return BrowserFooter(details: server.name)
        }
        if isShowingResults && !isLoaded { return BrowserFooter(details: searchSummary) }
        guard isLoaded, loadError == nil || loading.hasPartialListing else { return BrowserFooter() }
        var parts: [String]
        if isShowingResults {
            parts = results.status(shown: filter.isEmpty ? nodes.count : rows.count, searchSummary: searchSummary)
        } else {
            parts = [filter.isEmpty
                ? String(localized: "\(nodes.count) items", comment: "plural")
                : String(localized: "\(rows.count.formatted()) of \(nodes.count) items", comment: "plural")]
        }
        if loading.hasPartialListing {
            parts.insert(String(localized: "Loaded"), at: 0)
            parts.append(loadError == nil ? String(localized: "Loading…") : String(localized: "Listing incomplete"))
        }
        let selected = selectedEntries
        if !selected.isEmpty {
            let sizes = selected.map { $0.isDirectory ? folderSize($0.url)?.bytes : $0.size }
            let known = sizes.compactMap { $0 }
            parts.append(known.count == sizes.count
                ? String(localized: "\(selected.count) selected, \(Format.bytes(known.saturatingSum))", comment: "plural")
                : String(localized: "\(selected.count) selected", comment: "plural"))
        }
        var footer = BrowserFooter(details: parts.joined(separator: "  ·  "))
        footer.capacity = freeSpace ?? ""
        return footer
    }

    private var freeSpace: String? {
        guard !isShowingResults else { return nil }
        return volumeSpace.map {
            String(localized: "\(Format.bytes($0.free)) free on disk", comment: "Status bar: physically free space on the folder’s disk")
        }
    }

    var volumeSpaceDescription: String? {
        guard !isShowingResults, let space = volumeSpace else { return nil }
        var lines: [String] = []
        if let usage = space.usage { lines.append(usage.summary) }
        lines.append(String(localized: "\(Format.bytes(space.free)) physically free", comment: "Drive storage: unallocated space"))
        if let available = loading.space.availableIncludingReclaimable {
            lines.append(String(localized: "\(Format.bytes(available)) available including reclaimable space", comment: "Drive storage: macOS availability includes purgeable files"))
        }
        return lines.joined(separator: "\n")
    }
}
