import AppKit

final class SidebarViewController: NSViewController {
    private let readTrashSymbol: @MainActor () async -> String
    private(set) var trashRead: Task<Void, Never>?
    private var trashSymbol = "trash"
    let services: BrowserServices
    let fileDrops: SidebarFileDrops
    var preferences: Prefs { services.preferences }

    init(services: BrowserServices, readTrashSymbol: @escaping @MainActor () async -> String = { await Trash.homeSymbol() }) {
        self.services = services
        self.readTrashSymbol = readTrashSymbol
        fileDrops = SidebarFileDrops(services: services)
        shareLocations = ShareLocations(shares: [], snapshot: services.places.snapshot)
        tree = FolderTreeController(services: services, watchBudget: .shared)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    isolated deinit {
        stopObservingChanges()
        cloudRead?.cancel()
        trashRead?.cancel()
    }

    var onSelect: ((SidebarTarget) -> Void)?
    /// "Open in New Tab" from the context menu.
    var onOpenInNewTab: ((URL) -> Void)?

    let outline = SidebarOutlineView()
    private lazy var diskSpace = SidebarDiskSpace(cache: services.volumeSpace) { [weak self] url in
        self?.updateDiskCell(at: url)
    }
    private var stopped = false
    private(set) var cloudPopover: NSPopover?
    var visibleFolders: () -> [URL] = { [] }
    private var showingSidebar = false
    private var cloudActivity: CloudTransfers.Observation?
    private lazy var networkBrowser = services.nearbyServers()
    private var isBrowsingNetwork = false
    private var networkSearchFailed = false
    private var nearbyServers: [NearbyServer] = []
    private let placesScroll = NSScrollView()
    /// Folders mode (preferences.sidebarShowsTree): the tree instead of the sections.
    private let tree: FolderTreeController
    private var shareLocations: ShareLocations
    /// Opens the location a drag rests on, in the current pane.
    private lazy var springLoader = SpringLoader(view: outline, frame: { [weak self] folder in
        guard let self, let row = hoveredRow(for: folder) else { return nil }
        return outline.rect(ofRow: row)
    }, open: { [weak self] folder, _ in
        guard let self, let row = hoveredRow(for: folder) else { return }
        outline.selectRowIndexes([row], byExtendingSelection: false)
    })

    private func hoveredRow(for folder: URL) -> Int? {
        guard let window = outline.window else { return nil }
        return row(for: folder, at: outline.convert(window.mouseLocationOutsideOfEventStream, from: nil))
    }

    func row(for folder: URL, at point: NSPoint) -> Int? {
        let row = outline.row(at: point)
        guard let url = (outline.item(atRow: row) as? SidebarItem)?.url, url.fileViewKey == folder.fileViewKey else { return nil }
        return row
    }
    private(set) var layout = SidebarSectionLayout([], saved: [])
    var sections: [SidebarSection] { layout.visible }
    private var cloudFolders: [CloudFolder] = []
    private(set) var cloudRead: Task<Void, Never>?
    /// Sections being opened and closed to match what you chose, not by you.
    private var applyingCollapsed = false
    private var suppressSelection = false
    private var current: SidebarTarget?
    private var chosenRow: (group: String, target: SidebarTarget)?
    private var sectionDrop: (drag: Int, order: [String])?

    override func loadView() {
        let scroll = placesScroll
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        setUpOutline()
        scroll.documentView = outline
        ThemeStyle.bind(scroll, to: .sidebar)
        ThemeStyle.bind(outline, to: .sidebar)
        setUpTree()
        let container = ThemeSurfaceView()
        for child in [scroll, tree.view] {
            child.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(child)
            NSLayoutConstraint.activate(child.fillingConstraints(in: container))
        }
        view = container
        reload()
        refreshCloudFolders()
        showMode()
        observeChanges()
        trashMayHaveChanged()
    }

    /// Places as a source list: rows open, take drops and are dragged to reorder favorites.
    private func setUpOutline() {
        let column = NSTableColumn(identifier: .init("main"))
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.headerView = nil
        outline.style = .sourceList
        outline.floatsGroupRows = false
        outline.rowSizeStyle = .default
        outline.focusRingType = .none
        outline.allowsEmptySelection = true
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.action = #selector(rowClicked)
        outline.onReturn = { [weak self] in
            guard let self else { return false }
            return openAskedRow(outline.selectedRow)
        }
        outline.registerForDraggedTypes(FileDrop.types + [.sidebarFavorite, .sidebarSection])
        outline.onDragEnd = { [weak self] in
            self?.springLoader.cancel()
            self?.sectionDrop = nil
        }
        outline.setDraggingSourceOperationMask(.move, forLocal: true)
        outline.setDraggingSourceOperationMask([], forLocal: false)
        let menu = NSMenu()
        menu.delegate = self
        outline.menu = menu
    }

    /// The folder tree, shown instead of Places when chosen.
    private func setUpTree() {
        tree.onSelect = { [weak self] target in self?.onSelect?(target) }
        tree.onTrash = { [weak self] urls in self?.moveToTrash(urls) }
        tree.canTrash = { [copies = services.copies] urls in Self.canTrash(urls, copies: copies, mounts: MountPoints.current()) }
        tree.onOpenInNewTab = { [weak self] url in self?.onOpenInNewTab?(url) }
        tree.onEject = { [weak self] url in self?.eject(url) }
        tree.cloudProgress = { [weak self] url in self?.cloudProgress(at: url) }
        tree.addConnectionItems = { [weak self] connection, menu in self?.addConnectionItems(connection, to: menu) }
        tree.isEjecting = { [ejector = services.volumeEjector] url in ejector.isEjecting(url) }
        addChild(tree)
    }

    /// What changes the sidebar's sections: settings, disks, servers, tags, places, containers and the Trash.
    private func observeChanges() {
        preferences.notifications.addObserver(self, selector: #selector(prefsChanged), name: .prefsChanged, object: nil)
        placesScroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(diskRowsChanged), name: NSView.boundsDidChangeNotification,
                                               object: placesScroll.contentView)
        NotificationCenter.default.addObserver(self, selector: #selector(diskRowsChanged), name: VolumeCapacityCache.mountsChanged,
                                               object: services.volumeSpace)
        preferences.notifications.addObserver(self, selector: #selector(diskDisplayChanged), name: .sidebarDiskSpaceChanged, object: preferences)
        let center = services.workspaceNotifications
        NotificationCenter.default.addObserver(self, selector: #selector(refreshDiskSpace), name: NSApplication.didBecomeActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(refreshCloudFolders), name: NSApplication.didBecomeActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(applicationBecameActive), name: NSApplication.didBecomeActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(volumesChanged), name: NSWorkspace.didMountNotification, object: nil)
        center.addObserver(self, selector: #selector(volumesChanged), name: NSWorkspace.didUnmountNotification, object: nil)
        preferences.notifications.addObserver(self, selector: #selector(volumesChanged), name: .savedSearchesChanged, object: nil)
        preferences.notifications.addObserver(self, selector: #selector(volumesChanged), name: .workspacesChanged, object: nil)
        services.remote.notifications.addObserver(self, selector: #selector(volumesChanged), name: .remoteServersChanged, object: services.remote.servers)
        services.remote.notifications.addObserver(self, selector: #selector(volumesChanged), name: .networkSharesChanged, object: services.remote.shares)
        services.remote.notifications.addObserver(self, selector: #selector(volumesChanged), name: .remoteSessionsChanged, object: services.remote.status)
        // A tag used for the first time joins the Tags section.
        NotificationCenter.default.addObserver(self, selector: #selector(volumesChanged), name: .tagsChanged, object: services.tags)
        NotificationCenter.default.addObserver(self, selector: #selector(volumesChanged), name: .tagCatalogChanged, object: services.tags.catalog)
        Task { [catalog = services.tags.catalog] in await catalog.load() }
        preferences.notifications.addObserver(self, selector: #selector(favoritesChanged), name: .favoritesChanged, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(volumesChanged), name: .placesChecked, object: services.places)
        NotificationCenter.default.addObserver(self, selector: #selector(containersChanged), name: .containersChanged, object: services.containerStore)
        NotificationCenter.default.addObserver(self, selector: #selector(ejectionsChanged), name: .volumeEjectionsChanged,
                                               object: services.volumeEjector)
        preferences.notifications.addObserver(self, selector: #selector(collapsedSectionsChanged(_:)), name: .sidebarSectionsCollapsed, object: nil)
        preferences.notifications.addObserver(self, selector: #selector(sectionOrderChanged), name: .sidebarSectionOrderChanged, object: preferences)
        for name in [Notification.Name.sidebarHiddenChanged, .sidebarDevicesChanged] {
            preferences.notifications.addObserver(self, selector: #selector(sidebarLayoutChanged(_:)), name: name, object: preferences)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(trashMayHaveChanged),
                                               name: .operationLogChanged, object: services.transfers.history)
        for name in [Notification.Name.trashChanged, NSApplication.didBecomeActiveNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(trashMayHaveChanged), name: name, object: nil)
        }
    }

    @objc private func sidebarLayoutChanged(_ notification: Notification) {
        updateNetworkBrowsing()
        reload()
    }

    func reload() {
        shareLocations = ShareLocations(shares: services.remote.shares.all, snapshot: services.places.snapshot)
        let recents = SidebarItem(title: String(localized: "Recents", comment: "Sidebar item: recently used files"), target: .recents,
                                 symbol: "clock", hideKey: SidebarItem.recentsKey)
        let favorites = [recents] + Places.favorites(preferences: preferences, checks: services.places).map { SidebarItem($0) }
        let pinned = Set(favorites.compactMap(\.url?.fileViewKey))
        let waiting = waitingTarget
        displaySections([
            SidebarSection(id: "favorites", title: String(localized: "Favorites", comment: "Sidebar section title"), items: favorites),
            workspacesSection(), searchesSection(), frequentSection(besides: pinned), insightsSection(),
        ] + locationSections(besides: pinned) + [serversSection(), networkSection(), tagsSection()]) {
            if let current { highlight(current) }
            if let waiting, let row = matchingRow(for: waiting) { selectRow(row) }
        }
    }

    /// The selected row, when it still waits for Return: nothing is shown for it yet, so only the outline knows it.
    private var waitingTarget: SidebarTarget? {
        guard let item = outline.item(atRow: outline.selectedRow) as? SidebarItem, item.opensOnlyWhenAsked else { return nil }
        return item.target
    }

    @objc private func sectionOrderChanged() {
        let selected = outline.item(atRow: outline.selectedRow) as? SidebarItem
        displaySections(layout.defaults) {
            selectRow(selected.map { outline.row(forItem: $0) })
        }
    }

    private func displaySections(_ defaults: [SidebarSection], restoreSelection: () -> Void) {
        let wasSuppressed = suppressSelection
        suppressSelection = true
        defer { suppressSelection = wasSuppressed }
        layout = SidebarSectionLayout(defaults, saved: preferences.sidebarSectionOrder, hiddenSectionIDs: preferences.hiddenSidebarSections,
                                      hiddenItemKeys: preferences.hiddenSidebarItems)
        applyingCollapsed = true
        outline.reloadData()
        applyingCollapsed = false
        applyCollapsed()
        restoreSelection()
    }

    private func workspacesSection() -> SidebarSection {
        let workspaces = services.workspaces.all.map { workspace in
            let item = SidebarItem(title: workspace.name, target: .workspace(workspace.name), symbol: Workspaces.symbol(workspace))
            item.help = services.workspaces.help(workspace)
            return item
        }
        return SidebarSection(id: "workspaces", title: String(localized: "Workspaces", comment: "Sidebar section title: saved sets of tabs and panes"),
                              items: workspaces)
    }

    private func searchesSection() -> SidebarSection {
        let searches = services.savedSearches.all.map { SidebarItem(title: $0.name, target: .search($0), symbol: "magnifyingglass") }
        return SidebarSection(id: "searches", title: String(localized: "Searches", comment: "Sidebar section title: saved searches"), items: searches)
    }

    /// The folders opened most, besides the favorites (`pinned`), your home folder, the top and the Trash.
    private func frequentSection(besides pinned: Set<FilePathKey>) -> SidebarSection {
        let home = Places.home.fileViewKey
        let frequent = services.visits.ranked()
            .filter { !pinned.contains($0.fileViewKey) && $0.fileViewKey != home && $0.path != "/" && !Trash.isTrash($0)
                && services.places.isFolder($0.path) != false }
            .prefix(5)
            .map { SidebarItem(Place(title: services.places.name($0), url: $0, symbol: "folder")) }
        return SidebarSection(id: "frequent", title: String(localized: "Frequent", comment: "Sidebar section title: folders you open often"),
                              items: Array(frequent))
    }

    private func insightsSection() -> SidebarSection {
        SidebarSection(id: "insights", title: String(localized: "Insights", comment: "Sidebar section title: Large Files and Duplicates"), items: [
            SidebarItem(title: String(localized: "Large Files", comment: "Sidebar item"), target: .largeFiles,
                        symbol: "externaldrive.badge.exclamationmark", hideKey: SidebarItem.largeFilesKey),
            SidebarItem(title: String(localized: "Duplicates", comment: "Sidebar item: identical files"), target: .duplicates,
                        symbol: "square.on.square", hideKey: SidebarItem.duplicatesKey),
        ])
    }

    /// Mounted disks belong to exactly one section. Cloud folders, Containers and the Trash stay in Locations.
    private func locationSections(besides pinned: Set<FilePathKey>) -> [SidebarSection] {
        let serversHidden = preferences.hiddenSidebarSections.contains(SidebarSection.serversID)
        let disks = services.places.snapshot.volumes.compactMap { volume -> SidebarItem? in
            let share = shareLocations.share(on: volume)
            guard serversHidden || share == nil else { return nil }
            return SidebarItem(volume, kind: .disk, share: share)
        }
        let separate = preferences.sidebarSeparatesDevices
        let devices = SidebarSection(id: SidebarSection.devicesID, title: String(localized: "Devices", comment: "Sidebar section title: disks"),
                                    items: separate ? disks : [], isEnabled: separate)
        let containers = services.containerStore.engine.map { engine -> SidebarItem in
            let item = SidebarItem(title: String(localized: "Containers", comment: "Sidebar section title: Docker containers"), target: .containers,
                                   symbol: "shippingbox", hideKey: SidebarItem.containersKey)
            item.help = engine.name
            return item
        }
        let cloud = cloudFolders.filter { !pinned.contains($0.url.fileViewKey) }.map {
            SidebarItem(Place(title: $0.title, url: $0.url, symbol: "icloud"), kind: .cloudFolder)
        }
        let trash = SidebarItem(title: String(localized: "Trash", comment: "Sidebar item: the Trash"), target: .folder(Trash.home),
                                symbol: trashSymbol, hideKey: SidebarItem.hideKey(forFolder: Trash.home))
        let locations = SidebarSection(id: SidebarSection.locationsID, title: String(localized: "Locations", comment: "Sidebar section title: disks and the Trash"),
                                      items: (separate ? [] : disks) + cloud + [containers].compactMap { $0 } + [trash])
        return [devices, locations]
    }

    /// Saved connections stay here while offline. A mounted share keeps its folder and eject actions.
    private func serversSection() -> SidebarSection {
        let servers = services.remote.servers.all.map { server -> SidebarItem in
            let item = SidebarItem(title: server.name, target: .server(server.id),
                                   symbol: server.kind.isObjectStorage ? "externaldrive.connected.to.line.below" : "server.rack")
            item.help = server.address
            if services.remote.status.connected.contains(server.id) { item.tint = .systemGreen }
            return item
        }
        let shares = shareLocations.shares.map { SidebarItem(share: $0, volume: shareLocations.volume(for: $0)) }
        return SidebarSection(id: SidebarSection.serversID, title: String(localized: "Servers", comment: "Sidebar section title: saved connections"),
                              items: servers + shares)
    }

    private func networkSection() -> SidebarSection {
        let names = Dictionary(grouping: nearbyServers, by: \.name)
        return SidebarSection(id: SidebarSection.networkID, title: String(localized: "Network", comment: "Sidebar section title: servers found on the local network, as in Finder"),
                              items: nearbyServers.map { SidebarItem(nearby: $0, showsProtocol: names[$0.name, default: []].count > 1) })
    }

    /// Looks for servers only while the section can be seen.
    private func updateNetworkBrowsing() {
        let wanted = showingSidebar && !stopped && !preferences.sidebarShowsTree
            && !preferences.hiddenSidebarSections.contains(SidebarSection.networkID)
        guard wanted != isBrowsingNetwork else { return }
        isBrowsingNetwork = wanted
        if wanted {
            searchNetwork()
        } else {
            networkBrowser.stop()
            showNearbyServers([])
        }
    }

    /// Connect to Server says why nothing can be found; here the section stays away, as when there are no servers.
    private func searchNetwork() {
        networkSearchFailed = false
        networkBrowser.start(update: { [weak self] in self?.showNearbyServers($0) }, failed: { [weak self] _ in self?.networkSearchFailed = true })
    }

    /// A failed search doesn't recover by itself, even once you've allowed Local Network access in System Settings.
    @objc func applicationBecameActive(_ notification: Notification) {
        guard isBrowsingNetwork, networkSearchFailed else { return }
        showNearbyServers([])
        searchNetwork()
    }

    private func showNearbyServers(_ advertised: [NearbyServer]) {
        let thisComputer = networkBrowser.thisComputer
        let found = advertised.filter { $0.name != thisComputer }
        guard nearbyServers != found else { return }
        nearbyServers = found
        if !stopped { reload() }
    }

    /// The owner's visible tags, in catalog order. Each searches Spotlight; All Tags opens their settings.
    private func tagsSection() -> SidebarSection {
        var tags = services.tags.catalog.sidebarTags.map { tag in
            let item = SidebarItem(title: tag.shownName, target: .search(SavedSearch(name: tag.name, query: SpotlightQuery.term(forTag: tag.name), scopePath: nil)),
                                   symbol: tag.displayColor == nil ? "circle" : "circle.fill")
            item.tint = tag.displayColor ?? .secondaryLabelColor
            item.tagName = tag.name
            return item
        }
        tags.append(SidebarItem(title: String(localized: "All Tags…"), target: .tags, symbol: "tag", hideKey: SidebarItem.allTagsKey))
        return SidebarSection(id: "tags", title: String(localized: "Tags", comment: "Sidebar section title: Finder tags"), items: Array(tags))
    }

    /// Every section open except those you've hidden. The sidebar is rebuilt whenever a window comes forward (and
    /// when disks, servers or tags change), and that mustn't open them again.
    private func applyCollapsed() {
        let collapsed = preferences.collapsedSidebarSections
        applyingCollapsed = true
        for section in sections {
            if collapsed.contains(section.id) { outline.collapseItem(section) } else { outline.expandItem(section) }
        }
        applyingCollapsed = false
        diskRowsChanged()
    }

    /// Hidden or shown in another window's sidebar: this one follows.
    @objc private func collapsedSectionsChanged(_ notification: Notification) {
        guard notification.object as? SidebarViewController !== self else { return }
        applyCollapsed()
        if let current { highlight(current) }
    }

    /// Places or Folders, as set.
    private func showMode() {
        let showsTree = preferences.sidebarShowsTree
        let hiding = showsTree ? placesScroll : tree.view
        let hadFocus = (view.window?.firstResponder as? NSView).map { $0.isDescendant(of: hiding) } ?? false
        placesScroll.isHidden = showsTree
        tree.view.isHidden = !showsTree
        tree.isActive = showsTree
        diskRowsChanged()
        updateNetworkBrowsing()
        // Arrow keys mustn't keep moving through the list that just went away.
        if hadFocus { view.window?.makeFirstResponder(showsTree ? tree.focusView : outline) }
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        showingSidebar = true
        updateCloudActivity()
        updateNetworkBrowsing()
        refreshDiskSpace()
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        showingSidebar = false
        updateCloudActivity()
        updateNetworkBrowsing()
        diskSpace.display([])
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        diskRowsChanged()
    }

    private func stopObservingChanges() {
        preferences.notifications.removeObserver(self)
        services.remote.notifications.removeObserver(self)
        services.workspaceNotifications.removeObserver(self)
        NotificationCenter.default.removeObserver(self)
    }

    func stopBackgroundWork() {
        stopped = true
        stopObservingChanges()
        springLoader.cancel()
        fileDrops.cancel()
        tree.stopBackgroundWork()
        trashRead?.cancel()
        trashRead = nil
        cloudRead?.cancel()
        cloudRead = nil
        updateCloudActivity()
        updateNetworkBrowsing()
        diskSpace.display([])
    }

    private var visibleDiskRows: [(Int, URL)] {
        guard !stopped, isViewLoaded, !preferences.sidebarShowsTree, !outline.isHiddenOrHasHiddenAncestor,
              let window = outline.window, window.isVisible, window.occlusionState.contains(.visible) else { return [] }
        let range = outline.rows(in: outline.visibleRect)
        guard range.length > 0 else { return [] }
        return (range.location..<NSMaxRange(range)).compactMap { row in
            (outline.item(atRow: row) as? SidebarItem)?.diskURL.map { (row, $0) }
        }
    }

    @objc private func diskRowsChanged() { reconcileDiskRows(refresh: false) }
    @objc func refreshDiskSpace() { reconcileDiskRows(refresh: true) }

    private func reconcileDiskRows(refresh: Bool) {
        guard !applyingCollapsed else { return }
        let urls = preferences.sidebarShowsDiskSpace ? Set(visibleDiskRows.map(\.1)) : []
        diskSpace.display(urls, refresh: refresh)
    }

    @objc private func diskDisplayChanged() {
        diskRowsChanged()
        // Covered windows can retain their realized cells until they are uncovered.
        for section in sections {
            for item in section.items {
                guard let url = item.diskURL else { continue }
                let row = outline.row(forItem: item)
                if row >= 0 { showDiskSpace(at: row, url: url) }
            }
        }
    }

    private func updateDiskCell(at url: URL) {
        for (row, disk) in visibleDiskRows where disk == url { showDiskSpace(at: row, url: url) }
    }

    private func showDiskSpace(at row: Int, url: URL) {
        let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: false) as? SidebarCellView
        cell?.showFreeSpace(diskSpace.value(for: url))
    }

    @objc private func prefsChanged() { showMode() }

    /// An unsuccessful connection leaves the pane where it was. Restore its row so another
    /// click on the same connection produces a selection change in either sidebar mode.
    func restoreLocation() { highlight(current) }

    /// Selects the row for `target` (or nothing) without navigating.
    func highlight(_ target: SidebarTarget?) {
        current = target
        if case .folder(let url)? = target { tree.reveal(url) } else { tree.reveal(nil) }
        let preferred = chosenRow.flatMap { matches($0.target, target) ? $0.group : nil }
        let row = preferred.flatMap { matchingRow(for: target, inGroup: $0) } ?? matchingRow(for: target)
        let wasSuppressed = suppressSelection
        suppressSelection = true
        defer { suppressSelection = wasSuppressed }
        selectRow(row)
    }

    private func selectRow(_ row: Int?) {
        if let row, row >= 0 {
            outline.selectRowIndexes([row], byExtendingSelection: false)
        } else {
            outline.deselectAll(nil)
        }
    }

    private func matchingRow(for target: SidebarTarget?, inGroup group: String? = nil) -> Int? {
        for section in sections {
            for item in section.items where matches(item.target, target) {
                if let group, item.selectionGroup(in: section) != group { continue }
                let row = outline.row(forItem: item)
                if row >= 0 { return row }
            }
        }
        return nil
    }

    @objc func refreshCloudFolders() {
        guard !stopped else { return }
        cloudRead?.cancel()
        let read = services.cloudFolders
        cloudRead = Task { [weak self] in
            let folders = await read()
            guard !Task.isCancelled, let self, cloudFolders != folders else { return }
            cloudFolders = folders
            tree.cloudFolders = folders
            updateCloudActivity()
            reload()
        }
    }

    @objc private func volumesChanged() { reload(); refreshCloudFolders() }

    func eject(_ volume: URL) {
        services.volumeEjector.eject(volume, from: view.window)
    }

    @objc private func ejectionsChanged() {
        SidebarCellView.refreshEjectButtons(of: sections.flatMap(\.items).filter(\.isEjectable), in: outline)
        tree.ejectionsChanged()
    }

    func updateCloudActivity() {
        let transfers = services.cloudTransfers
        guard showingSidebar, !stopped, cloudFolders.contains(where: { $0.url.fileViewKey == transfers.drive.fileViewKey }) else {
            guard cloudActivity != nil else { return }
            NotificationCenter.default.removeObserver(self, name: CloudTransfers.changed, object: transfers)
            cloudActivity = nil
            cloudPopover?.close()
            cloudPopover = nil
            cloudTransfersChanged()
            return
        }
        if cloudActivity == nil {
            cloudActivity = transfers.observe()
            NotificationCenter.default.addObserver(self, selector: #selector(cloudTransfersChanged),
                                                   name: CloudTransfers.changed, object: transfers)
            cloudTransfersChanged()
        }
        cloudActivity?.display(visibleFolders())
    }

    func cloudProgress(at url: URL?) -> SidebarCellView.CloudProgress? {
        guard cloudActivity != nil, url?.fileViewKey == services.cloudTransfers.drive.fileViewKey else { return nil }
        let snapshot = services.cloudTransfers.snapshot
        guard snapshot.isActive else { return nil }
        return SidebarCellView.CloudProgress(fraction: snapshot.amount?.fraction, help: CloudTransfersList.summary(snapshot),
                                             showFiles: { [weak self] button in self?.showCloudTransfers(from: button) })
    }

    @objc private func cloudTransfersChanged() {
        if !services.cloudTransfers.snapshot.isActive { cloudPopover?.close() }
        for item in sections.flatMap(\.items) where item.url?.fileViewKey == services.cloudTransfers.drive.fileViewKey {
            let row = outline.row(forItem: item)
            guard row >= 0 else { continue }
            (outline.view(atColumn: 0, row: row, makeIfNecessary: false) as? SidebarCellView)?.showCloudProgress(cloudProgress(at: item.url))
        }
        tree.cloudProgressChanged()
    }

    private func showCloudTransfers(from button: NSView) {
        guard button.window != nil, cloudActivity != nil, services.cloudTransfers.snapshot.isActive else { return }
        cloudPopover?.close()
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = CloudTransfersList(transfers: services.cloudTransfers)
        cloudPopover = popover
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .maxX)
    }

    @objc private func favoritesChanged() {
        services.places.refresh()
        volumesChanged()
    }

    /// The Containers item comes and goes with the engine; containers starting and stopping don't touch the sidebar.
    private var showsContainers = false

    @objc private func containersChanged() {
        let engine = services.containerStore.engine != nil
        guard engine != showsContainers else { return }
        showsContainers = engine
        reload()
    }


    private func matches(_ a: SidebarTarget, _ b: SidebarTarget?) -> Bool {
        switch (a, b) {
        case (.folder(let x), .folder(let y)?): x.fileViewKey == y.fileViewKey
        case (.recents, .recents?), (.duplicates, .duplicates?), (.largeFiles, .largeFiles?): true
        case (.search(let x), .search(let y)?): x == y
        case (.containers, .containers?): true
        case (.workspace(let x), .workspace(let y)?): x == y
        case (.server(let x), .server(let y)?): x == y
        case (.share(let x), .share(let y)?): x.id == y.id
        case (.nearby(let x), .nearby(let y)?): x == y
        case (.share(let share), .folder(let url)?): shareLocations.volume(for: share)?.url.fileViewKey == url.fileViewKey
        // Anywhere in that server's files.
        case (.server(let id), .folder(let url)?): services.remote.copies.server(containing: url)?.server.id == id
        // Anywhere in the containers or their files.
        case (.containers, .folder(let url)?): services.copies.containerCopies.contains(url)
        default: false
        }
    }

    @objc func removeSearch(_ sender: NSMenuItem) {
        guard let search = sender.representedObject as? SavedSearchBox else { return }
        services.savedSearches.remove(search.search)
    }
}

extension SidebarViewController: NSOutlineViewDataSource, NSOutlineViewDelegate {
    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        if let section = item as? SidebarSection { return section.items.count }
        return item == nil ? sections.count : 0
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        if let section = item as? SidebarSection {
            return section.items.indices.contains(index) ? section.items[index] : section
        }
        return sections.indices.contains(index) ? sections[index] : (sections.first ?? SidebarSection(id: "", title: "", items: []))
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        item is SidebarSection
    }

    func outlineView(_ outlineView: NSOutlineView, isGroupItem item: Any) -> Bool {
        item is SidebarSection
    }

    func outlineViewItemDidCollapse(_ notification: Notification) {
        sectionToggled(notification, collapsed: true)
    }

    func outlineViewItemDidExpand(_ notification: Notification) {
        sectionToggled(notification, collapsed: false)
    }

    /// Hide or Show on a section's title: remembered for every window and the next launch.
    private func sectionToggled(_ notification: Notification, collapsed: Bool) {
        guard !applyingCollapsed, let section = notification.userInfo?["NSObject"] as? SidebarSection else { return }
        diskRowsChanged()
        var hidden = preferences.collapsedSidebarSections
        guard hidden.contains(section.id) != collapsed else { return }
        if collapsed { hidden.insert(section.id) } else { hidden.remove(section.id) }
        preferences.collapsedSidebarSections = hidden
        preferences.notifications.post(name: .sidebarSectionsCollapsed, object: self)
    }

    /// A workspace opens a window, and a found server connects, when clicked (`rowClicked`), or with Return once it's
    /// selected with the keyboard; selecting it with the arrow keys alone opens nothing.
    func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool {
        item is SidebarItem
    }

    func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? {
        item is SidebarItem ? SidebarRowView() : nil
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        if let section = item as? SidebarSection {
            let id = NSUserInterfaceItemIdentifier("Header")
            let cell = outlineView.makeView(withIdentifier: id, owner: nil) as? NSTableCellView ?? {
                let cell = NSTableCellView()
                cell.identifier = id
                let label = NSTextField(labelWithString: "")
                label.translatesAutoresizingMaskIntoConstraints = false
                cell.addSubview(label)
                cell.textField = label
                NSLayoutConstraint.activate([
                    label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                    label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                ])
                return cell
            }()
            cell.textField?.stringValue = section.title
            return cell
        }
        guard let item = item as? SidebarItem else { return nil }
        let id = NSUserInterfaceItemIdentifier("Item")
        let cell = outlineView.makeView(withIdentifier: id, owner: nil) as? SidebarCellView ?? {
            let cell = SidebarCellView()
            cell.identifier = id
            return cell
        }()
        cell.configure(title: item.title, symbol: item.symbol, tint: item.tint, help: item.help, ejection: ejection(for: item),
                       space: item.diskURL.flatMap { diskSpace.value(for: $0) }, progress: cloudProgress(at: item.url))
        return cell
    }

    func currentFolder(_ folder: SidebarFolder?) -> URL? {
        folder?.current(in: services.places, shares: services.remote.shares)
    }

    private func ejection(for item: SidebarItem) -> SidebarCellView.Ejection? {
        guard item.isEjectable, let folder = item.folder else { return nil }
        return SidebarCellView.Ejection(isUnderway: { [ejector = services.volumeEjector] in ejector.isEjecting(folder.url) },
                                       perform: { [weak self] in
            guard let self, let url = currentFolder(folder) else { return }
            eject(url)
        })
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !suppressSelection, let item = outline.item(atRow: outline.selectedRow) as? SidebarItem else { return }
        if item.opensOnlyWhenAsked { return }
        if let section = sections.first(where: { $0.items.contains { $0 === item } }) {
            chosenRow = (item.selectionGroup(in: section), item.target)
        }
        onSelect?(item.target)
    }

    // Favorites can be dragged to reorder them, and the folders you could add to Favorites (Frequent, Locations) can be
    // dragged in among them. A private type, so dropping one anywhere else never moves the folder on disk.
    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? {
        if let section = item as? SidebarSection {
            let writer = NSPasteboardItem()
            writer.setString(section.id, forType: .sidebarSection)
            return writer
        }
        guard let item = item as? SidebarItem, let url = item.url, isFavorite(item) || canAddToFavorites(item) else { return nil }
        let pasteboardItem = NSPasteboardItem()
        pasteboardItem.setString(url.path, forType: .sidebarFavorite)
        return pasteboardItem
    }

    private var favoritesSection: SidebarSection? { sections.first { $0.id == "favorites" } }

    func isFavorite(_ item: SidebarItem) -> Bool {
        item.url != nil && favoritesSection?.items.contains { $0 === item } == true
    }

    func isFrequent(_ item: SidebarItem) -> Bool {
        sections.first { $0.id == "frequent" }?.items.contains { $0 === item } == true
    }

    /// A folder row that isn't a favorite yet: not the Trash, a tag or a disk you can eject.
    func canAddToFavorites(_ item: SidebarItem) -> Bool {
        guard let url = item.url, item.tint == nil, !item.isEjectable, !Trash.isTrash(url) else { return false }
        return !isFavorite(item)
    }

    /// The rows ahead of the favorite folders: Recents, while it's shown.
    private var rowsBeforeFavoriteFolders: Int { favoritesSection?.items.first?.target == .recents ? 1 : 0 }

    /// Where between the favorites a drop lands (Recents stays first), or nil when it isn't between them.
    private func favoriteIndex(_ item: Any?, _ childIndex: Int) -> Int? {
        guard let section = item as? SidebarSection, section === favoritesSection, (0...section.items.count).contains(childIndex)
        else { return nil }
        return max(0, childIndex - rowsBeforeFavoriteFolders)
    }

    // Folders dropped between favorites are added there; files dropped on a location move or copy with Finder's rules
    // (shared with every view). Command requests a move across disks and Option requests a copy.
    func outlineView(_ outlineView: NSOutlineView, validateDrop info: NSDraggingInfo, proposedItem item: Any?,
                     proposedChildIndex index: Int) -> NSDragOperation {
        if info.draggingPasteboard.types?.contains(.sidebarSection) == true {
            springLoader.cancel()
            sectionDrop = nil
            guard let gap = sectionGap(item, index), let order = sectionOrder(for: info, at: gap) else { return [] }
            sectionDrop = (info.draggingSequenceNumber, order)
            outlineView.setDropItem(nil, dropChildIndex: gap)
            return .move
        }
        // Files resting on a location spring it open; reordering favorites doesn't.
        let isReorder = info.draggingPasteboard.string(forType: .sidebarFavorite) != nil
        let copies = services.copies
        let urls = isReorder ? [] : FileDrop.urls(info, copies: copies)
        let resting = index == NSOutlineViewDropOnItemIndex ? currentFolder((item as? SidebarItem)?.folder) : nil
        springLoader.hover(resting.flatMap { folder in
            // A favorite can be a package (an app): springing would open its insides. Dropping on the Trash trashes.
            urls.isEmpty || FileDrop.isInside(urls, folder, during: info) || DragFacts.of(info).isPackage(folder)
                || Trash.isTrash(folder) || !SpringLoader.canOpen(folder, browsing: nil, during: info) ? nil : folder
        }, drag: info.draggingSequenceNumber)
        if isReorder {
            if favoriteIndex(item, index) != nil { return .move }
            // Reordering only: retarget a drop anywhere else in Favorites to just below its first row.
            if let favorite = item as? SidebarItem, isFavorite(favorite),
               let row = favoritesSection?.items.firstIndex(where: { $0 === favorite }) {
                outlineView.setDropItem(favoritesSection, dropChildIndex: max(rowsBeforeFavoriteFolders, row))
                return .move
            }
            return []
        }
        if favoriteIndex(item, index) != nil {
            // Not a read-only copy's folders: they're gone when Strata quits.
            let facts = DragFacts.of(info)
            let folders = urls.filter { !ReadOnlyCopies.contains($0, copies: copies) && (facts.isPlainFolder($0) || $0.hasDirectoryPath) }
            return folders.isEmpty ? [] : .link
        }
        guard let target = resting else { return [] }
        if Trash.isTrash(target) {
            return fileDrops.trashOperation(info) { Self.canTrash(urls, copies: copies, mounts: MountPoints.current()) }
        }
        return FileDrop.operation(urls, into: target, info: info, copies: copies)
    }

    func outlineView(_ outlineView: NSOutlineView, acceptDrop info: NSDraggingInfo, item: Any?, childIndex index: Int) -> Bool {
        springLoader.cancel()
        if info.draggingPasteboard.types?.contains(.sidebarSection) == true {
            defer { sectionDrop = nil }
            // A section can appear or disappear between showing the insertion line and receiving the drop.
            guard item == nil, sectionDrop?.drag == info.draggingSequenceNumber,
                  let order = sectionOrder(for: info, at: index), order == sectionDrop?.order else { return false }
            preferences.sidebarSectionOrder = order
            return true
        }
        let copies = services.copies
        if let at = favoriteIndex(item, index) {
            if let path = info.draggingPasteboard.string(forType: .sidebarFavorite), !path.isEmpty {
                addFavorites([URL(filePath: path, directoryHint: .isDirectory)], at: at)
            } else {
                addFavorites(FileDrop.urls(info, copies: copies).filter { !ReadOnlyCopies.contains($0, copies: copies) }, at: at)
            }
            return true
        }
        guard let folder = (item as? SidebarItem)?.folder else { return false }
        let urls = FileDrop.urls(info, copies: copies)
        if Trash.isTrash(folder.url) {
            guard fileDrops.allowsTrash(info), Self.canTrash(urls, copies: copies, mounts: MountPoints.current()) else { return false }
            moveToTrash(urls)
            return true
        }
        return fileDrops.accept(urls, into: folder, info: info, in: view)
    }

    private func sectionOrder(for drag: NSDraggingInfo, at gap: Int) -> [String]? {
        guard drag.draggingSource as? NSOutlineView === outline,
              let id = drag.draggingPasteboard.string(forType: .sidebarSection) else { return nil }
        return layout.moving(id, toGap: gap)
    }

    private func sectionGap(_ parent: Any?, _ childIndex: Int) -> Int? {
        if parent == nil { return childIndex }
        guard let section = parent as? SidebarSection, let index = sections.firstIndex(where: { $0 === section }) else { return nil }
        if childIndex == NSOutlineViewDropOnItemIndex { return index }
        return childIndex == section.items.count ? index + 1 : nil
    }
}

/// Finder-style selection: a soft gray rounded highlight, with the label keeping its normal color.
final class SidebarRowView: NSTableRowView {
    static let selectionInset: CGFloat = 10

    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }

    override var isEmphasized: Bool {
        get { false }
        set {}
    }

    override func drawSelection(in dirtyRect: NSRect) {
        guard selectionHighlightStyle != .none else { return }
        let rect = bounds.insetBy(dx: Self.selectionInset, dy: 1)
        let ink: NSColor = ThemeStyle.options.palette == .system || ThemeStyle.highContrast || effectiveAppearance.isHighContrast
            ? .labelColor : ThemeStyle.accent
        ink.withAlphaComponent(ThemeStyle.highContrast || effectiveAppearance.isHighContrast ? 0.25 : 0.1).setFill()
        NSBezierPath(roundedRect: rect, xRadius: 8, yRadius: 8).fill()
    }
}

/// What a sidebar row's label and symbol measure at one of the sidebar sizes of System Settings ▸ Appearance. Its
/// rows are as tall as AppKit makes them for that size, and its text is as large as AppKit's own in a source list;
/// the symbol stays a point larger than the text, as it is at the medium size.
struct SidebarMetrics {
    /// The medium size's text, and the room its widest symbol takes: the other sizes keep that proportion.
    private static let mediumTextSize: CGFloat = 13
    private static let mediumSymbolWidth: CGFloat = 18

    let textSize: CGFloat

    /// A cell no table has sized, or told a size that is none of the three, is shown as the medium one.
    init(_ size: NSTableView.RowSizeStyle) {
        textSize = switch size {
        case .small: 11
        case .large: 15
        default: Self.mediumTextSize
        }
    }

    var symbolSize: CGFloat { textSize + 1 }
    /// Tag dots are smaller than the other symbols, like Finder's.
    var tagDotSize: CGFloat { textSize - 3 }
    var symbolWidth: CGFloat { (Self.mediumSymbolWidth * textSize / Self.mediumTextSize).rounded() }
    /// Never under the 20 points the Mac's guidelines ask of a control.
    var buttonSize: CGFloat { max(symbolWidth, 20) }
}

/// Finder's macOS 26 look: monochrome symbol and label that keep their color when selected, at the size the system's
/// sidebar setting asks for.
final class SidebarCellView: NSTableCellView {
    /// What a disk's eject button does. Whether that disk is ejecting is asked each time the button is shown.
    struct Ejection {
        let isUnderway: () -> Bool
        let perform: () -> Void
    }

    struct CloudProgress {
        let fraction: Double?
        let help: String
        let showFiles: (NSView) -> Void
    }

    static func refreshEjectButtons(of items: [Any], in outline: NSOutlineView) {
        for item in items {
            let row = outline.row(forItem: item)
            guard row >= 0 else { continue }
            (outline.view(atColumn: 0, row: row, makeIfNecessary: false) as? SidebarCellView)?.refreshEjectButton()
        }
    }

    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private let capacity = NSTextField(labelWithString: "")
    private let usageBar = DiskUsageBar()
    /// Raised while the usage bar is under the name.
    private lazy var titleCenter = label.centerYAnchor.constraint(equalTo: centerYAnchor)
    private var rowHelp: String?
    private let titleToCapacity: NSLayoutConstraint
    private let ejectButton = NSButton()
    private let iconWidth: NSLayoutConstraint
    private let ejectButtonSize: NSLayoutConstraint
    private let capacityBeforeAccessory: NSLayoutConstraint
    private var ejection: Ejection?
    let cloudButton = CloudProgressButton()

    /// Explicit colors: the source-list style recolors the semantic label color with the accent on selection.
    /// Fully opaque with Increase Contrast.
    private static let ink = ThemeStyle.panelLabel
    private static let iconInk = ThemeStyle.panelIcon

    override init(frame: NSRect) {
        iconWidth = icon.widthAnchor.constraint(equalToConstant: 0)
        ejectButtonSize = ejectButton.widthAnchor.constraint(equalToConstant: 0)
        titleToCapacity = label.trailingAnchor.constraint(equalTo: capacity.leadingAnchor)
        capacityBeforeAccessory = capacity.trailingAnchor.constraint(equalTo: ejectButton.leadingAnchor, constant: -4)
        super.init(frame: frame)
        usageBar.translatesAutoresizingMaskIntoConstraints = false
        usageBar.isHidden = true
        icon.translatesAutoresizingMaskIntoConstraints = false
        label.translatesAutoresizingMaskIntoConstraints = false
        label.lineBreakMode = .byTruncatingTail
        capacity.translatesAutoresizingMaskIntoConstraints = false
        capacity.alignment = .right
        capacity.lineBreakMode = .byTruncatingTail
        capacity.setContentHuggingPriority(.required, for: .horizontal)
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        setUpEjectButton()
        addSubview(icon)
        addSubview(label)
        addSubview(capacity)
        addSubview(usageBar)
        addSubview(ejectButton)
        cloudButton.translatesAutoresizingMaskIntoConstraints = false
        cloudButton.isHidden = true
        addSubview(cloudButton)
        let capacityAtEdge = capacity.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2)
        capacityAtEdge.priority = .defaultHigh
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            icon.centerYAnchor.constraint(equalTo: label.centerYAnchor),
            iconWidth,
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 7),
            titleToCapacity, capacityAtEdge,
            capacity.firstBaselineAnchor.constraint(equalTo: label.firstBaselineAnchor),
            titleCenter,
            usageBar.leadingAnchor.constraint(equalTo: label.leadingAnchor),
            usageBar.trailingAnchor.constraint(equalTo: capacity.trailingAnchor),
            usageBar.topAnchor.constraint(equalTo: label.bottomAnchor, constant: 1),
            usageBar.heightAnchor.constraint(equalToConstant: DiskUsageBar.height),
            // Inside the selection's rounded highlight, as in Finder.
            ejectButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -(SidebarRowView.selectionInset + 4)),
            ejectButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            ejectButtonSize,
            ejectButton.heightAnchor.constraint(equalTo: ejectButton.widthAnchor),
        ] + cloudButton.fillingConstraints(in: ejectButton))
        applySize()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func setUpEjectButton() {
        ejectButton.translatesAutoresizingMaskIntoConstraints = false
        ejectButton.title = ""
        ejectButton.isBordered = false
        ejectButton.imagePosition = .imageOnly
        ejectButton.image = NSImage(systemSymbolName: "eject", accessibilityDescription: nil)
        ejectButton.target = self
        ejectButton.action = #selector(ejectClicked)
        ejectButton.isHidden = true
        ejectButton.refusesFirstResponder = true
        ejectButton.setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    private var tint: NSColor?

    func configure(title: String, symbol: String, tint: NSColor? = nil, help: String? = nil, ejection: Ejection? = nil,
                   space: VolumeSpace? = nil, progress: CloudProgress? = nil) {
        label.stringValue = title
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        self.tint = tint
        rowHelp = help
        self.ejection = ejection
        showEjectButton(named: title)
        showFreeSpace(space)
        showCloudProgress(progress)
        applySize()
        applyColors()
    }

    func showFreeSpace(_ space: VolumeSpace?) {
        capacity.stringValue = space.map { Format.bytes($0.free) } ?? ""
        capacity.isHidden = space == nil
        titleToCapacity.constant = space == nil ? 0 : -5
        if space != nil, !cloudButton.isHidden { showCloudProgress(nil) }
        layoutAccessory()
        showUsage(space?.usage?.fraction)
        toolTip = space.map(capacityHelp) ?? rowHelp
        setAccessibilityHelp(toolTip)
    }

    private func capacityHelp(_ space: VolumeSpace) -> String {
        let free = String(localized: "\(Format.bytes(space.free)) free", comment: "Physically free space on the disk")
        var lines = [rowHelp, free].compactMap { $0 }
        if let usage = space.usage {
            let percent = usage.fraction.formatted(.percent.precision(.fractionLength(0...1)))
            lines.append("\(usage.summary) (\(percent))")
        }
        return lines.joined(separator: "\n")
    }

    /// Align all disk figures, including those on rows without an eject button.
    private func layoutAccessory() {
        capacityBeforeAccessory.isActive = ejection != nil || !capacity.isHidden || !cloudButton.isHidden
    }

    private func showUsage(_ fraction: Double?) {
        usageBar.isHidden = fraction == nil
        usageBar.fraction = fraction ?? 0
        titleCenter.constant = fraction == nil ? 0 : -(DiskUsageBar.height + 1) / 2
    }

    /// In the eject button's place: iCloud Drive is never ejected.
    func showCloudProgress(_ progress: CloudProgress?) {
        let progress = ejection == nil && capacity.isHidden ? progress : nil
        cloudButton.isHidden = progress == nil
        cloudButton.fraction = progress?.fraction
        cloudButton.toolTip = progress?.help
        cloudButton.setAccessibilityLabel(progress?.help)
        cloudButton.onClick = progress?.showFiles
        layoutAccessory()
    }

    private func refreshEjectButton() {
        ejectButton.isEnabled = ejection?.isUnderway() == false
    }

    /// On every disk's row, as in Finder, not only under the pointer.
    private func showEjectButton(named title: String) {
        let shown = ejection != nil
        let name = shown ? String(localized: "Eject “\(title)”") : nil
        ejectButton.isHidden = !shown
        ejectButton.toolTip = name
        ejectButton.setAccessibilityLabel(name)
        setAccessibilityCustomActions(shown ? [NSAccessibilityCustomAction(name: String(localized: "Eject"), target: self,
                                                                            selector: #selector(performEjection))] : [])
        refreshEjectButton()
    }

    /// The eject button, when it's shown at `point` (in this cell).
    func shownEjectButton(at point: NSPoint) -> NSButton? {
        !ejectButton.isHidden && ejectButton.frame.contains(point) ? ejectButton : nil
    }

    @objc private func ejectClicked() { _ = performEjection() }

    @objc private func performEjection() -> Bool {
        guard let ejection, !ejection.isUnderway() else { return false }
        ejection.perform()
        return true
    }

    /// The table gives each of its rows' cells the size it shows them at: the system's sidebar size.
    override var rowSizeStyle: NSTableView.RowSizeStyle {
        didSet { applySize() }
    }

    private func applySize() {
        let metrics = SidebarMetrics(rowSizeStyle)
        label.font = .systemFont(ofSize: metrics.textSize)
        capacity.font = .monospacedDigitSystemFont(ofSize: metrics.textSize - 2, weight: .regular)
        icon.symbolConfiguration = tint == nil ? .init(pointSize: metrics.symbolSize, weight: .regular)
            : .init(pointSize: metrics.tagDotSize, weight: .semibold)
        iconWidth.constant = metrics.symbolWidth
        ejectButton.symbolConfiguration = .init(pointSize: metrics.textSize, weight: .regular)
        ejectButtonSize.constant = metrics.buttonSize
        cloudButton.diameter = metrics.textSize + 3
    }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { applyColors() }
    }

    private func applyColors() {
        label.textColor = Self.ink
        capacity.textColor = Self.iconInk
        icon.contentTintColor = tint ?? Self.iconInk
        ejectButton.contentTintColor = Self.iconInk
        usageBar.needsDisplay = true
        cloudButton.needsDisplay = true
    }
}

/// Clicks on a workspace or found server, the Trash's symbol and what's dropped on it, and adding favorites.
extension SidebarViewController {
    @objc private func rowClicked() {
        openAskedRow(outline.clickedRow)
    }

    /// Opens the workspace or found server at `row` (click, Return, VoiceOver's press); the row for where this window
    /// is gets the selection back. False when the row opens as soon as it's selected.
    @discardableResult
    private func openAskedRow(_ row: Int) -> Bool {
        guard let item = outline.item(atRow: row) as? SidebarItem, item.opensOnlyWhenAsked else { return false }
        restoreLocation()
        if case .workspace(let name) = item.target {
            if let workspace = services.workspaces.named(name) { services.workspaces.open(workspace, from: view.window) }
        } else {
            onSelect?(item.target)
        }
        return true
    }

    @objc private func trashMayHaveChanged() {
        guard !stopped else { return }
        trashRead?.cancel()
        trashRead = Task { [weak self, readTrashSymbol] in
            guard !Task.isCancelled else { return }
            let symbol = await readTrashSymbol()
            guard let self, !Task.isCancelled else { return }
            trashRead = nil
            showTrashSymbol(symbol)
        }
    }

    private func showTrashSymbol(_ symbol: String) {
        trashSymbol = symbol
        tree.showTrashSymbol(symbol)
        guard let item = sections.lazy.flatMap(\.items).first(where: { $0.url == Trash.home }), item.symbol != symbol else { return }
        item.symbol = symbol
        outline.reloadItem(item)
    }

    /// Files dropped on the Trash go there like ⌘⌫: undoable, in History, and Put Back knows where they came from.
    /// Not what's already in a Trash, a Trash itself, a read-only copy or a whole disk (`mounts`: where disks are
    /// mounted, which the kernel says without asking any of them).
    static func canTrash(_ urls: [URL], copies: CopyProviders, mounts: Set<String>) -> Bool {
        !urls.isEmpty && !urls.contains { url in
            !FileOps.canTrash(spelled: url, copies: copies) || isMountPoint(url, in: mounts)
        }
    }

    /// As spelled and standardized: standardizing drops a leading /private that a mount point keeps.
    private static func isMountPoint(_ url: URL, in mounts: Set<String>) -> Bool {
        [url.path, url.lexicallyStandardized.path].contains { path in
            mounts.contains(path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path)
        }
    }

    @discardableResult
    func moveToTrash(_ urls: [URL]) -> Task<Void, Never>? {
        guard !urls.isEmpty, let window = viewIfLoaded?.window else { return nil }
        let undo = window.undoManager
        let files = services.files
        let present = services.windows.alert
        return Task { [weak window] in
            do {
                try await files.trash(urls, undo: undo)
            } catch let noTrash as FileOps.NoTrash {
                guard !Task.isCancelled, FileAlerts.canStillAsk(in: window) else { return }
                let confirming = Deletion.confirm(.noTrash(noTrash), in: window, files: files, canAsk: { true }, present: present) {}
                await Deletion.finishPlanning(confirming)
            } catch {
                guard !Task.isCancelled, FileAlerts.canStillAsk(in: window) else { return }
                present(NSAlert(error: error), window) { _ in }
            }
        }
    }

    func addFavorites(_ urls: [URL], at index: Int?) {
        let preferences = preferences, places = services.places
        Task { await Places.addFavorites(urls, at: index, preferences: preferences, checks: places) }
    }
}

final class SavedSearchBox: NSObject {
    let search: SavedSearch
    init(search: SavedSearch) { self.search = search }
}

/// The sidebar's outline, telling the controller when a drag leaves or ends (to stop spring loading).
final class SidebarOutlineView: NSOutlineView, FileDragSource {
    var onDragEnd: (() -> Void)?
    /// Only the folder tree drags files. Places are rearranged with their own pasteboard type.
    private let draggedCopies: CopyProviders?

    init(draggedCopies: CopyProviders? = nil) {
        self.draggedCopies = draggedCopies
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { return nil }

    /// Return (or Enter) on the selected row; true when it was handled.
    var onReturn: (() -> Bool)?

    /// AppKit gives a click on an enabled eject button to the button. One that reaches the outline anyway, as a busy
    /// disabled button passes it on, goes no further: the row isn't selected, and nothing navigates. A Control-click
    /// still opens the menu.
    override func mouseDown(with event: NSEvent) {
        guard !event.modifierFlags.contains(.control), let button = ejectButton(at: convert(event.locationInWindow, from: nil)) else {
            return super.mouseDown(with: event)
        }
        if button.isEnabled { button.mouseDown(with: event) }
    }

    private func ejectButton(at point: NSPoint) -> NSButton? {
        let rowIndex = row(at: point), columnIndex = column(at: point)
        guard rowIndex >= 0, columnIndex >= 0,
              let cell = view(atColumn: columnIndex, row: rowIndex, makeIfNecessary: false) as? SidebarCellView else {
            return nil
        }
        return cell.shownEjectButton(at: convert(point, to: cell))
    }

    func permissions(for pasteboard: NSPasteboard) -> FileDragPermissions {
        guard let draggedCopies else { return FileDragPermissions([]) }
        return FileDragPermissions(pasteboard, copies: draggedCopies)
    }

    override func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        let mask = super.draggingSession(session, sourceOperationMaskFor: context)
        guard let draggedCopies else { return mask }
        return FileDrop.sourceMask(mask, session, copies: draggedCopies)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == KeyCode.returnKey || event.keyCode == KeyCode.numpadEnter, onReturn?() == true { return }
        // Native type selection here would open a different folder on the first letter.
        if case .type = FileViewKey.from(event), let window, let owner = window.windowController as? BrowserWindowController {
            let target = owner.browser.focusView
            if Self.canTakeTyping(target, in: window), window.makeFirstResponder(target), window.firstResponder === target {
                target.keyDown(with: event)
            } else {
                if window.firstResponder !== self { window.makeFirstResponder(self) }
                Sounds.beep()
            }
            return
        }
        super.keyDown(with: event)
    }

    /// Checked before moving focus: a refused move would leave the window itself focused, and a hidden view would
    /// filter a list nobody sees.
    static func canTakeTyping(_ view: NSView, in window: NSWindow) -> Bool {
        view.window === window && !view.isHiddenOrHasHiddenAncestor && view.acceptsFirstResponder
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        super.draggingExited(sender)
        onDragEnd?()
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        DragFacts.end(sender)
        // No super: NSTableView doesn't implement this optional NSDraggingDestination method, and calling it throws
        // inside the drag's completion, which leaves the app unable to start another drag.
        onDragEnd?()
    }
}
