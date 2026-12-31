import AppKit

extension NSToolbarItem.Identifier {
    static let pathBar = Self("pathBar")
    static let search = Self("search")
    static let viewMode = Self("viewMode")
    static let dualPane = Self("dualPane")
    static let share = Self("share")
    static let sidebarMode = Self("sidebarMode")
}

/// One browser window (or tab): one or two panes, each with its own place and history, sharing the sidebar,
/// path bar, search field and inspector, which follow whichever pane has focus.
final class BrowserWindowController: NSWindowController, NSWindowDelegate {
    static let largeFilesQuery = "kind:file size:>500mb"
    private static let defaultContentSize = NSSize(width: 1240, height: 780)

    private var transfersPanel: TransfersPanel?

    @objc func showTransfers(_ sender: Any?) {
        guard !isClosed else { return }
        if transfersPanel == nil {
            transfersPanel = TransfersPanel(queue: services.transfers, reveal: { [weak self] job in
                if let folder = job.revealDestination { self?.navigate(to: folder, select: job.createdItems.last) }
            }, closed: { [weak self] in self?.transfersPanel = nil })
        }
        transfersPanel?.showWindow(sender)
    }

    private weak var publishSheet: SFTPPublishController?
    private weak var selectedFilesSheet: SelectedFilesController?
    let imageComparison = ImageComparisonPanel()
    let services: BrowserServices
    private(set) lazy var navigationGestures = BrowserNavigation(owner: self)
    /// The window's sides, left then right, each with its tabs.
    var sides: [PaneSide]
    private var isChangingSides = false
    var tabDrag: PaneTabDrag?
    var tabFileDrag: TabFileDrag?
    /// The panes on show, left then right.
    var panes: [Pane] { sides.map(\.pane) }
    /// Every tab of every side, on show or not.
    var allPanes: [Pane] { sides.flatMap(\.tabs) }
    /// What Dual Pane hid, until it is turned on again; see `toggleDualPane(at:)`.
    var hiddenSide: HiddenSide?
    var hiddenSideRestore: Task<Void, Never>?
    var hiddenSideRequest: UUID?
    /// The pane with focus, always one of `panes`; navigation, search and the inspector act on it.
    private(set) var pane: Pane
    var onClose: (() -> Void)?

    let split: MainSplitViewController
    let pathBar: PathBar
    let toolbarItems = WindowToolbarItems()
    private var toolbarCustomization: BrowserToolbar?
    private var responderObservation: NSKeyValueObservation?
    private var inspectorObservation: NSKeyValueObservation?
    /// Searches and Recents follow the index as it changes, at most every couple of seconds: something in your home
    /// folder is always changing (caches, logs), and searching the whole index on each change kept the CPU busy.
    let indexRefresh = RefreshThrottle(interval: 2)
    /// Index changes accumulated while `indexRefresh` waits for its throttle window.
    var pendingSearchChanges = IndexChanges()
    private(set) lazy var palette = CommandPalette()
    var browser: BrowserViewController { pane.browser }
    /// In dual pane, the pane that isn't focused (Copy and Move to Other Pane send there).
    var otherBrowser: BrowserViewController? { panes.first { $0 !== pane }?.browser }
    var splitController: NSSplitViewController { split }
    var isDualPane: Bool { sides.count > 1 }

    var destination: Destination {
        get { pane.destination }
        set { pane.navigate(to: newValue) }
    }

    var location: URL { pane.location }

    init(location: URL, selection: [URL] = [], secondPane: URL? = nil, services: BrowserServices, frame: SavedWindowFrame? = nil) {
        self.services = services
        pathBar = PathBar(preferences: services.preferences, places: services.places, index: services.index, copies: services.copies,
                          names: services.folderNames, clipboard: services.clipboard)
        let first = Pane(location: location, services: services)
        sides = [PaneSide(first)]
        pane = first
        split = MainSplitViewController(firstPane: sides[0].container, services: services)
        let window = Self.makeWindow(tabbingIdentifier: services.windowTabbingIdentifier)
        super.init(window: window)
        services.windowSession.cancelRestoration()

        window.navigation = navigationGestures
        window.delegate = self
        window.contentViewController = split
        window.setContentSize(Self.defaultContentSize)
        services.windowSession.place(window, frame: frame)

        configure(first)
        wireStrip(of: sides[0].container)
        wireBars()
        observeChanges()
        observeFocus(in: window)
        go(.folder(first.location), selection: selection, recordHistory: false)
        if let secondPane { toggleDualPane(at: secondPane) }
        // AppKit's first measurement must see the restored frame and the final pane arrangement.
        setUpToolbar(in: window)
        ThemeStyle.apply(to: window)
        remembersWindowFrame = true
    }

    private static func makeWindow(tabbingIdentifier: NSWindow.TabbingIdentifier) -> BrowserWindow {
        let window = BrowserWindow(
            contentRect: NSRect(origin: .zero, size: defaultContentSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        window.titleVisibility = .hidden
        window.toolbarStyle = .unified
        window.tabbingIdentifier = tabbingIdentifier
        window.minSize = NSSize(width: 760, height: 420)
        window.isRestorable = false
        return window
    }

    private func setUpToolbar(in window: BrowserWindow) {
        let toolbar = NSToolbar(identifier: services.preferences.domainName + ".main")
        toolbar.delegate = self
        toolbarCustomization = BrowserToolbar(toolbar, services: services, window: window)
    }

    private func wireBars() {
        split.sidebar.visibleFolders = { [weak self] in
            guard let self, !isClosed else { return [] }
            return panes.flatMap { pane -> [URL] in
                let browser = pane.browser
                guard browser.isLoaded, !browser.isShowingResults, browser.loading.error == nil else { return [] }
                return browser.foldersShown
            }
        }
        split.sidebar.onSelect = { [weak self] target in self?.open(target) }
        split.sidebar.onOpenInNewTab = { [weak self] url in
            self?.openTab(at: url)
        }
        pathBar.onNavigate = { [weak self] url, select in self?.navigate(to: url, select: select) }
        pathBar.onFinishEditing = { [weak self] in self?.focusList() }
    }

    private func observeChanges() {
        NotificationCenter.default.addObserver(self, selector: #selector(indexPhaseChanged), name: .indexPhaseDidChange,
                                               object: services.index)
        NotificationCenter.default.addObserver(self, selector: #selector(indexChanged), name: .indexDidChange, object: services.index)
        NotificationCenter.default.addObserver(self, selector: #selector(transfersChanged), name: TransferQueue.didChangeNotification,
                                               object: services.transfers)
        NotificationCenter.default.addObserver(self, selector: #selector(indexSwitched), name: .indexDidSwitch, object: services.index)
        NotificationCenter.default.addObserver(self, selector: #selector(gitStatusChanged), name: .gitStatusDidChange, object: services.git)
        NotificationCenter.default.addObserver(self, selector: #selector(gitIntegrationChanged), name: .gitIntegrationDidChange, object: services.git)
        NotificationCenter.default.addObserver(self, selector: #selector(folderNamesRead), name: .folderNamesRead,
                                               object: services.folderNames)
        NotificationCenter.default.addObserver(self, selector: #selector(computerVolumesChanged), name: .placesChecked,
                                               object: services.places)
        services.preferences.notifications.addObserver(self, selector: #selector(sidebarModePrefChanged), name: .prefsChanged, object: nil)
        services.remote.notifications.addObserver(self, selector: #selector(serverDisconnected(_:)), name: .remoteServerDisconnected, object: services.remote.servers)
        for (name, action) in [(Notification.Name.volumeEjectionStarting, #selector(volumeEjectionStarting(_:))),
                               (.volumeEjected, #selector(volumeEjected(_:)))] {
            NotificationCenter.default.addObserver(self, selector: action, name: name, object: services.volumeEjector)
        }
        for name in [NSWorkspace.willUnmountNotification, NSWorkspace.didUnmountNotification] {
            services.workspaceNotifications.addObserver(self, selector: #selector(volumeUnmounted(_:)), name: name, object: nil)
        }
        // The Inspector's Cloud row follows downloads and uploads.
        NotificationCenter.default.addObserver(self, selector: #selector(cloudStatusChanged), name: .cloudStatusChanged,
                                               object: services.cloud)
        NotificationCenter.default.addObserver(self, selector: #selector(containerCopyProblem(_:)), name: .containerCopyProblem, object: nil)
    }

    private func stopObservingChanges() {
        responderObservation = nil
        inspectorObservation = nil
        services.preferences.notifications.removeObserver(self)
        services.remote.notifications.removeObserver(self)
        services.workspaceNotifications.removeObserver(self)
        NotificationCenter.default.removeObserver(self)
    }

    /// Clicking into a pane gives it focus, and the Inspector refreshes when it's shown again.
    private func observeFocus(in window: BrowserWindow) {
        responderObservation = window.observe(\.firstResponder, options: [.new]) { [weak self] window, _ in
            MainActor.assumeIsolated {
                guard let self, let view = window.firstResponder as? NSView,
                      let owner = self.panes.first(where: { view.isDescendant(of: $0.host.view) }), owner !== self.pane else { return }
                self.activate(owner)
            }
        }
        inspectorObservation = split.inspectorItem.observe(\.isCollapsed) { [weak self] _, _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.split.inspectorItem.isCollapsed { self.split.inspector.stopPreviewing() }
                // Shown, it catches up; hidden, it asks no more about what it showed.
                self.refreshPanels()
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func windowDidEnterFullScreen(_ notification: Notification) {
        if let window { ThemeStyle.apply(to: window) }
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        if let window { ThemeStyle.apply(to: window) }
    }

    func windowDidFailToEnterFullScreen(_ window: NSWindow) { finishThemeTransition(in: window) }

    func windowDidFailToExitFullScreen(_ window: NSWindow) { finishThemeTransition(in: window) }

    private func finishThemeTransition(in window: NSWindow) {
        window.titlebarAccessoryViewControllers.compactMap { $0 as? ToolbarThemeController }
            .forEach { $0.finishFullScreenTransition() }
    }

    func configure(_ pane: Pane) {
        pane.browser.delegate = self
        pane.browser.refreshResults = { [weak pane] in pane?.search.refreshAfterFileChanges() }
        pane.browser.isOnShow = { [weak self, weak pane] in
            guard let self, let pane else { return false }
            return !isClosed && isOnShow(pane)
        }
        pane.browser.owningWindow = { [weak self, weak pane] in
            guard let self, let pane, !isClosed, side(of: pane) != nil else { return nil }
            return window
        }
        pane.opening.onNoticeChange = { [weak self, weak pane] in
            guard let self, let pane, isOnShow(pane) else { return }
            updatePaneBars()
        }
        pane.search.onSummary = { [weak self, weak pane] summary in
            guard let self, let pane, case .search = pane.destination, pane.browser.isOnShow() else { return }
            pane.scopeBar?.setSummary(summary)
            if isDualPane { updatePaneStatus(pane) }
        }
        pane.host.onActivate = { [weak self, weak pane] in
            guard let self, let pane else { return }
            activate(pane)
            pane.browser.focus(in: window)
        }
        pane.host.pathBar.onActivate = { [weak self, weak pane] in
            guard let self, let pane else { return }
            activate(pane)
        }
        pane.host.pathBar.onNavigate = { [weak self, weak pane] url, select in
            guard let self, let pane else { return }
            activate(pane)
            go(.folder(url.lexicallyStandardized), in: pane, select: select)
            pane.browser.focus(in: window)
        }
        pane.host.pathBar.onFinishEditing = { [weak self, weak pane] in
            guard let self, let pane else { return }
            pane.browser.focus(in: window)
        }
        let tab: () -> Bool = { [weak self] in
            guard let self, isDualPane else { return false }
            focusOtherPane(nil)
            return true
        }
        pane.browser.onTab = tab
        pane.browser.outlineView.onTab = tab
    }

    // MARK: - Panes

    var canChangeSides: Bool { !isClosed && !isChangingSides }

    /// AppKit can call back into the window while its split view and the order used by Compare disagree.
    func changeSides(_ change: () -> Void) {
        guard canChangeSides else { return }
        isChangingSides = true
        defer { isChangingSides = false }
        change()
    }

    @objc func toggleDualPane(_ sender: Any?) {
        toggleDualPane(at: nil)
    }

    /// View ▸ Folder Tree in Sidebar: the tree of folders instead of Favorites, Locations and the rest (every window).
    @objc func toggleFolderTree(_ sender: Any?) {
        services.preferences.sidebarShowsTree.toggle()
        if split.splitViewItems.first?.isCollapsed == true { split.toggleSidebar(nil) }
    }

    @objc func focusOtherPane(_ sender: Any?) {
        guard canChangeSides, let other = panes.first(where: { $0 !== pane }) else { return }
        activate(other)
        other.browser.focus(in: window)
    }

    /// Both panes' folders, left then right, when two panes each show a folder and neither is inside the other as
    /// spelled (a sync between them would copy a folder into itself, or trash one side's own folder; the compare checks
    /// where they really are as it reads them).
    var paneFolders: (left: URL, right: URL)? {
        guard panes.count == 2, case .folder(let left) = panes[0].destination, case .folder(let right) = panes[1].destination
        else { return nil }
        // Not a copy Strata fills in (a server's, a container's, an archive's): a sync can't write into one.
        guard !ReadOnlyCopies.contains(left, copies: services.copies), !ReadOnlyCopies.contains(right, copies: services.copies) else { return nil }
        guard !FolderCompare.nested(PathSpelling.short(left), PathSpelling.short(right)) else { return nil }
        return (left, right)
    }

    func comparisonPair(for entry: FileEntry, in browser: BrowserViewController) -> ImageComparisonPanel.Pair? {
        guard let position = panes.firstIndex(where: { $0.browser === browser }), let pair = ImageComparisonPanel.Pair(panes: panes),
              entry.url == (position == 0 ? pair.left : pair.right) else { return nil }
        return pair
    }

    private var canComparePanes: Bool {
        guard canChangeSides, let window else { return false }
        return window.attachedSheet == nil
    }

    @objc func compareImages(_ sender: Any?) {
        guard canComparePanes, let pair = ImageComparisonPanel.Pair(panes: panes) else { return }
        imageComparison.show(pair, from: browser.focusView, services: services)
    }

    @objc func compareSelectedFiles(_ sender: Any?) {
        guard canComparePanes, let pair = SelectedFilePair(panes: panes) else { return }
        if let captured = (sender as? NSMenuItem)?.representedObject as? SelectedFilePair, captured != pair { return }
        let sheet = SelectedFilesController(pair: pair, preferences: services.preferences)
        selectedFilesSheet = sheet
        contentViewController?.presentAsSheet(sheet)
    }

    var publishPair: SFTPPublishController.Pair? {
        guard panes.count == 2, case .folder(let left) = panes[0].destination, case .folder(let right) = panes[1].destination else { return nil }
        for (local, remote) in [(left, right), (right, left)] {
            if !ReadOnlyCopies.contains(local, copies: services.copies),
               let (server, _) = services.remote.copies.server(containing: remote), server.kind == .sftp {
                return .init(local: local, folder: remote, server: server, leftRevision: panes[0].browser.navigationRevision,
                             rightRevision: panes[1].browser.navigationRevision)
            }
        }
        return nil
    }

    func invalidateComparisonsIfNeeded() {
        if let sheet = publishSheet, sheet.pair != publishPair { sheet.closeSheet() }

        if let sheet = selectedFilesSheet, sheet.pair != SelectedFilePair(panes: panes) {
            sheet.stop()
            sheet.dismiss(nil)
            selectedFilesSheet = nil
        }
        guard let pair = imageComparison.pair, pair != ImageComparisonPanel.Pair(panes: panes) else { return }
        imageComparison.close()
    }

    /// View ▸ Compare with Other Pane: what differs between the two folders, and a sync.
    @objc func compareWithOtherPane(_ sender: Any?) {
        guard canComparePanes, let window else { return }
        if let pair = publishPair {
            let sheet = SFTPPublishController(pair: pair, files: services.remote.files, hidden: services.preferences.showHidden)
            publishSheet = sheet
            contentViewController?.presentAsSheet(sheet)
            return
        }
        guard let (left, right) = paneFolders else { return }
        let controller = CompareController(left: left, right: right, undo: window.undoManager, transfers: services.transfers, preferences: services.preferences)
        contentViewController?.presentAsSheet(controller)
    }

    /// Copies (or moves) the selection into the other pane's folder, like a commander's F5/F6.
    @objc func copyToOtherPane(_ sender: Any?) { transferToOtherPane(move: false) }
    @objc func moveToOtherPane(_ sender: Any?) { transferToOtherPane(move: true) }

    private func transferToOtherPane(move: Bool) {
        guard !isClosed, let other = panes.first(where: { $0 !== pane }), case .folder = other.destination,
              let target = other.browser.displayedDirectory else { return }
        let urls = browser.selectedURLs
        guard !urls.isEmpty else { return }
        switch OtherPaneTransfer.route(into: target, copies: services.copies, servers: services.remote.copies) {
        case .server: return other.browser.serverCommands.copy(urls, into: target, move: move)
        case .refused: return
        case .queue: break
        }
        let revision = other.browser.navigationRevision
        let job = services.transfers.enqueue(urls, to: target, mode: move ? .move : .copy,
                                               undo: window?.undoManager, conflicts: .sheet(for: window))
        job.onFinish = { [weak self, weak other] job in
            guard job.state == .finished,
                  let self, !isClosed, let other, allPanes.contains(where: { $0 === other }),
                  other.browser.navigationRevision == revision,
                  other.browser.displayedDirectory?.fileViewKey == target.fileViewKey else { return }
            let created = job.createdItems
            guard !created.isEmpty else { return }
            other.browser.select(created)
        }
    }

    /// Completion for a reviewed operation. Keep its original pane and navigation, including leaving and returning
    /// to the same folder, and let the next applied listing select its results instead of guessing a delay.
    func selectionAfterOperation() -> ([URL]) -> Void {
        let origin = pane, revision = pane.navigationRevision, folder = pane.location.lexicallyStandardized.fileViewKey
        return { [weak self, weak origin] results in
            guard let self, let origin, origin.navigationRevision == revision,
                  allPanes.contains(where: { $0 === origin }) else { return }
            origin.browser.pending.selection = results.filter { $0.deletingLastPathComponent().lexicallyStandardized.fileViewKey == folder }
            switch origin.destination {
            case .folder: origin.browser.reloadFolder(nil)
            case .search, .recents, .duplicates: origin.search.run()
            case .computer: break
            }
        }
    }

    func activate(_ newPane: Pane) {
        guard newPane !== pane, panes.contains(where: { $0 === newPane }) else { return }
        pane.host.pathBar.cancelEditing()
        pane = newPane
        updateChrome()
        refreshPanels()
    }

    func updateHeaders() {
        split.sidebar.updateCloudActivity()
        let dualAddressBars = isDualPane && services.preferences.dualPaneAddressBars
        if dualAddressBars, pathBar.isEditing { pathBar.cancelEditing() }
        toolbarItems.pathBar?.isHidden = dualAddressBars
        for p in panes { syncPathBar(p.host.pathBar, for: p) }
        showHeaderTitles()
        updateTabStrips()
        updatePaneBars()
    }

    /// While the tab strips show, they carry the titles: a header stays only for its address bar.
    private func showHeaderTitles() {
        let visible = isDualPane && (!showsTabStrips || services.preferences.dualPaneAddressBars)
        for p in panes {
            let title = p.title
            p.host.setHeader(visible: visible, title: title.text, symbol: title.symbol, active: p === pane,
                             showsPathBar: services.preferences.dualPaneAddressBars)
        }
    }

    /// Finder's names arrived for folders on show: the title and the panes' headers use them.
    @objc private func folderNamesRead() {
        if case .folder(let location) = destination {
            let shown = (browser.mode == .columns ? pane.columnLocation : nil) ?? location
            window?.title = Places.displayName(shown, copies: services.copies, names: services.folderNames)
        }
        showHeaderTitles()
        updateTabStrips()
    }

    private func syncPathBar(_ bar: PathBar, for p: Pane) {
        guard !bar.isEditing else { return }
        switch p.destination {
        case .folder(let url):
            let shown = (p.browser.mode == .columns ? p.columnLocation : nil) ?? url
            if bar.url != shown || bar.isShowingTitle { bar.url = shown }
            updateGitChrome(on: bar, destination: p.destination, location: shown)
        case .search, .duplicates, .recents, .computer:
            // Results: the path bar keeps the pane's place, without a repository, under the results' title.
            guard let title = ResultsTitle(p.destination) else { return }
            if bar.url != p.location { bar.url = p.location }
            bar.gitRoot = nil
            bar.branchPill.model = nil
            bar.showTitle(title.pathBar, symbol: title.symbol)
        }
    }

    // MARK: - Navigation

    func navigate(to url: URL, select: URL? = nil, recordHistory: Bool = true) {
        go(.folder(url.lexicallyStandardized), select: select, recordHistory: recordHistory)
    }

    /// Inspector mount links can point into a copy that has not been listed yet. Its owner prepares the path before
    /// the pane navigates; an ordinary local folder opens immediately.
    @discardableResult
    func openFolder(_ folder: URL) -> Task<Void, Never>? {
        guard !isClosed else { return nil }
        let copies = services.copies
        guard copies.contains(folder) else { navigate(to: folder); return nil }
        return openFolder(operation: {
            guard await copies.reveal(folder) else { throw CocoaError(.fileReadNoSuchFile) }
            return folder
        }, failed: { _ in Sounds.beep() })
    }

    private func open(_ target: SidebarTarget) {
        switch target {
        case .folder(let url): navigate(to: url)
        case .recents: go(.recents)
        case .tags: services.showSettingsPage(.tags)
        case .search(let saved): go(.search(saved.query, scope: saved.scopePath.flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }))
        case .duplicates: go(.duplicates)
        case .largeFiles: go(.search(Self.largeFilesQuery, scope: nil))
        case .containers: openContainers()
        case .workspace(let name): if let workspace = services.workspaces.named(name) { services.workspaces.open(workspace) }
        case .server(let id): if let server = services.remote.servers.server(id: id) { openServer(server) }
        case .share(let share): openShare(share)
        }
    }

    /// The containers of the engine Strata found, as folders.
    private func openContainers() {
        guard let engine = services.containerStore.engine, let folder = try? services.copies.containerCopies.prepare(engine) else {
            Sounds.beep()
            return
        }
        navigate(to: folder)
    }

    /// Shows a container's files: its read-only copy, filled in from the container as you browse.
    @discardableResult
    func openContainer(_ id: String) -> Task<Void, Never> {
        let open = services.openContainer
        return openFolder(operation: { try await open(id) }, failed: { _ in Sounds.beep() })
    }

    /// Async destinations keep their originating pane, even when the other pane gets focus while waiting.
    @discardableResult
    func openFolder(in originPane: Pane? = nil, notice: FolderOpenSession.Notice? = nil,
                    operation: @escaping @Sendable () async throws -> URL,
                    failed: @escaping (Error) -> Void) -> Task<Void, Never> {
        guard !isClosed else { return Task {} }
        if let originPane, !allPanes.contains(where: { $0 === originPane }) { return Task {} }
        navigationGestures.cancel()
        let origin = originPane ?? pane
        let canPresent = origin.browser.currentPresentation()
        return origin.opening.open(notice: notice, operation: operation) { [weak self, weak origin] result in
            guard let self, !isClosed, let origin, allPanes.contains(where: { $0 === origin }) else { return }
            switch result {
            case .success(let folder): go(.folder(folder.lexicallyStandardized), in: origin)
            case .failure(let error):
                if pane === origin { split.sidebar.restoreLocation() }
                if canPresent() { failed(error) }
            }
        }
    }

    func go(_ target: Destination, in targetPane: Pane? = nil, select: URL?, recordHistory: Bool = true) {
        go(target, in: targetPane, selection: select.map { [$0] } ?? [], recordHistory: recordHistory)
    }

    /// `countVisit: false` for folders only passed through (spring loading): they don't become frequent places. A tab
    /// in the background goes there too, but changes no window chrome and takes no focus.
    func go(_ target: Destination, in targetPane: Pane? = nil, selection: [URL] = [], recordHistory: Bool = true,
            countVisit: Bool = true) {
        let p = targetPane ?? pane
        p.deferred = nil
        // A link or Finder alias to a folder shows that folder, by its own path, once its read has said where it led
        // (`browser(_:landedAt:asked:)`): nothing here asks the disk.
        p.columnLocation = nil
        p.waiting = nil
        p.search.leave(for: target)
        if recordHistory, target != p.destination {
            p.history.leave(p.destination)
        }
        p.host.pathBar.cancelEditing()
        if p === pane { pathBar.cancelEditing() }
        p.navigate(to: target)
        switch target {
        case .folder(let url):
            p.location = url
            p.countsVisitOnLanding = countVisit
            p.readFolderEntry(url) { [weak self, weak p] in self?.refreshPanelsIfFocused(p) }
            p.browser.load(url, selection: selection)
        case .search, .recents, .duplicates:
            p.search.run()
        case .computer:
            p.browser.showComputer(services.places.snapshot.volumes, selection: selection)
            services.places.refresh()
        }
        if p === pane {
            updateChrome()
            if !(window?.firstResponder is NSTextView) { focusList() }
        } else if isOnShow(p) {
            updateHeaders()
        } else {
            updateTabStrips()
        }
    }

    /// Only the window-wide controls follow focus.
    func updateChrome() {
        switch destination {
        case .folder(let url):
            let url = (browser.mode == .columns ? pane.columnLocation : nil) ?? url
            pathBar.url = url
            updateGitChrome()
            split.sidebar.highlight(.folder(url))
            window?.title = Places.displayName(url, copies: services.copies, names: services.folderNames)
            // Not a container's copy: dragging the title's icon would hand out what isn't fully read yet.
            window?.representedURL = services.copies.contains(url) ? nil : url
            setSearchField("")
        case .search(let text, let scope):
            setSearchField(text)
            showResultsTitle()
            if text == Self.largeFilesQuery && scope == nil {
                split.sidebar.highlight(.largeFiles)
            } else {
                split.sidebar.highlight(services.savedSearches.all.first { $0.query == text && $0.scopePath == scope?.path }.map { .search($0) })
            }
        case .computer:
            setSearchField("")
            showResultsTitle()
            split.sidebar.highlight(nil)
        case .duplicates, .recents:
            setSearchField("")
            showResultsTitle()
            split.sidebar.highlight(destination == .duplicates ? .duplicates : .recents)
        }
        syncViewModeItem()
        window?.toolbar?.validateVisibleItems()
        updateHeaders()
    }

    /// The query itself, so a search shows what was asked (Large Files by name).
    private func showResultsTitle() {
        guard let title = ResultsTitle(destination) else { return }
        pathBar.showTitle(title.pathBar, symbol: title.symbol)
        window?.title = title.window
        window?.representedURL = nil
    }

    func focusList() {
        browser.focus(in: window)
    }

    private func setSearchField(_ text: String) {
        guard let field = toolbarItems.search?.searchField, field.stringValue != text else { return }
        field.stringValue = text
    }

    private func childToSelect(in destination: Destination, from origin: Destination) -> URL? {
        guard case .folder(let from) = origin else { return nil }
        if destination == .computer {
            return from.path == "/" || services.places.snapshot.volumes.contains { $0.url.fileViewKey == from.fileViewKey } ? from : nil
        }
        guard case .folder(let target) = destination else { return nil }
        return ParentFolder.child(of: target, toward: from)
    }

    @objc func goBack(_ sender: Any?) {
        _ = navigateHistory(.back, in: pane)
    }

    @discardableResult func navigateHistory(_ direction: BrowserNavigation.Direction, in owner: Pane) -> Bool {
        guard !isClosed, window?.attachedSheet == nil, panes.contains(where: { $0 === owner }) else { return false }
        guard owner.history.canGo(direction) else { return false }
        activate(owner)
        guard pane === owner, !isClosed, let next = pane.history.step(direction, from: destination) else { return false }
        go(next, select: childToSelect(in: next, from: destination), recordHistory: false)
        return true
    }

    @objc func goForward(_ sender: Any?) {
        _ = navigateHistory(.forward, in: pane)
    }

    @objc func goToEnclosingFolder(_ sender: Any?) {
        guard destination != .computer else { return }
        if case .folder = destination {
            // In column view "here" is the focused column's folder, not the first column's.
            let current = (browser.mode == .columns ? browser.columns.activeDirectory : nil) ?? location
            switch ParentFolder.up(from: current, containers: services.copies.containerCopies, servers: services.remote.copies,
                                   volumes: services.places.snapshot.volumes.map(\.url)) {
            case .to(let parent, let selecting):
                if browser.mode == .columns, browser.columns.focusParentColumn() { return }
                navigate(to: parent, select: selecting)
            case .computer(let selecting): go(.computer, select: selecting)
            case .refused:
                if browser.mode == .columns, browser.columns.focusParentColumn() { return }
                Sounds.beep()
            }
        } else {
            navigate(to: location)
        }
    }

    @objc func goHome(_ sender: Any?) { navigate(to: Places.home) }
    @objc func goDesktop(_ sender: Any?) { navigate(to: Places.home.appending(path: "Desktop")) }
    @objc func goDocuments(_ sender: Any?) { navigate(to: Places.home.appending(path: "Documents")) }
    @objc func goDownloads(_ sender: Any?) { navigate(to: Places.home.appending(path: "Downloads")) }
    @objc func goApplications(_ sender: Any?) { navigate(to: URL(fileURLWithPath: "/Applications")) }
    @objc func goComputer(_ sender: Any?) {
        guard destination != .computer else { return }
        go(.computer)
    }

    @objc private func computerVolumesChanged() {
        guard !isClosed else { return }
        for owner in allPanes where owner.destination == .computer {
            owner.browser.showComputer(services.places.snapshot.volumes)
        }
    }

    @objc func goRecents(_ sender: Any?) { go(.recents) }
    @objc func goTrash(_ sender: Any?) { navigate(to: Trash.home) }
    func showDuplicates() { go(.duplicates) }
    @objc func goToFolder(_ sender: Any?) {
        if isDualPane && services.preferences.dualPaneAddressBars {
            pane.host.pathBar.beginEditing()
        } else {
            revealToolbarItem(.pathBar)
            pathBar.beginEditing()
        }
    }
    @objc func focusSearch(_ sender: Any?) {
        revealToolbarItem(.search)
        if case .search(let text, _) = destination { setSearchField(text) }
        toolbarItems.search?.beginSearchInteraction()
    }

    /// Ask Strata needs something to work on: a selection, or a folder with items.
    private var canAskStrata: Bool {
        guard !browser.isInsideArchive, !browser.isLoadingFolder else { return false }
        guard case .folder = destination else { return !browser.selectedURLs.isEmpty }
        return !browser.selectedURLs.isEmpty || !browser.topLevelEntries.isEmpty
    }

    /// Volumes ⌘E would eject: selected volume roots, else the volume whose top level is showing.
    private var ejectTargets: [URL] {
        let ejector = services.volumeEjector
        let selected = ejector.ejectable(browser.selectedURLs)
        if !selected.isEmpty { return selected }
        guard case .folder = destination else { return [] }
        let shown = (browser.mode == .columns ? pane.columnLocation : nil) ?? location
        var seen = Set<FilePathKey>()
        return ejector.ejectable([location, shown]).filter { seen.insert(VolumeEjector.key($0)).inserted }
    }

    @objc func ejectVolume(_ sender: Any?) {
        for url in ejectTargets { services.volumeEjector.eject(url, from: window) }
    }

    func panesShowing(_ volume: URL) -> [Pane] {
        allPanes.filter { shown(on: volume, by: $0) != nil }
    }

    /// What `pane` shows on the disk at `volume`: its folder, a deeper column, or a search's scope. Recents,
    /// Duplicates and a search everywhere show nothing of one disk.
    private func shown(on volume: URL, by pane: Pane) -> URL? {
        var places: [URL] = []
        switch pane.destination {
        case .folder:
            if pane.browser.mode == .columns, let column = pane.columnLocation { places.append(column) }
            places.append(pane.location)
        case .search(_, let scope?): places.append(scope)
        case .search, .recents, .duplicates, .computer: break
        }
        return places.first { VolumeEjector.isOnVolume($0, volume) }
    }

    private static func volume(in notification: Notification, key: String) -> URL? {
        notification.userInfo?[key] as? URL
    }

    /// Before the disk is handed to macOS, and for good, as Finder closes a disk's windows: going Home asks each pane's
    /// reads, previews and folder sizes there to stop, which would keep the disk busy.
    @objc private func volumeEjectionStarting(_ notification: Notification) {
        guard let volume = Self.volume(in: notification, key: VolumeEjector.volumeKey) else { return }
        leave(volume)
    }

    @objc private func volumeEjected(_ notification: Notification) {
        guard let volume = Self.volume(in: notification, key: VolumeEjector.volumeKey) else { return }
        leave(volume)
    }

    /// About to be ejected in Finder, or gone: unplugged, or taken along with a disk Strata ejected. A pane on a share
    /// keeps its folder, as one on a disconnected server does, so its workspace and the session don't lose it.
    @objc private func volumeUnmounted(_ notification: Notification) {
        guard let volume = VolumeEjector.unmounting(notification) else { return }
        leave(volume, keepingShares: true)
    }

    private func leave(_ volume: URL, keepingShares: Bool = false) {
        guard !isClosed else { return }
        let kept = keepingShares ? share(of: volume) : nil
        for p in allPanes {
            guard let place = shown(on: volume, by: p) else {
                // Results stay; "this folder" and the session no longer name the disk they were opened from.
                if VolumeEjector.isOnVolume(p.location, volume) { settleHome(p) }
                continue
            }
            let waiting = kept.map { WaitingFolder(path: place.path, mode: p.browser.mode.rawValue, mountPoint: $0.mountPoint,
                                                    address: $0.address) }
            go(.folder(services.homeFolder), in: p, recordHistory: false, countVisit: false)
            p.waiting = waiting
        }
    }

    private func settleHome(_ p: Pane) {
        p.location = services.homeFolder
        p.columnLocation = nil
        if p === pane { updateChrome() }
    }

    /// Where the share at `volume` was mounted and the address that mounts it again, as the disks last read say.
    private func share(of volume: URL) -> (mountPoint: String, address: String)? {
        let volumes = services.places.snapshot.volumes
        guard let disk = volumes.first(where: { VolumeEjector.key($0.url) == VolumeEjector.key(volume) }),
              let share = Workspaces.shares(for: [disk.url.path], on: volumes)?.first else { return nil }
        return (share.key, share.value)
    }

    override func newWindowForTab(_ sender: Any?) { openTab(at: location) }

    /// With "Open new tabs in each pane" a tab in the focused side, else a native window tab, as the setting is now.
    private func openTab(at location: URL) {
        guard !isClosed else { return }
        if services.preferences.tabsInPanes {
            openPaneTab(at: location)
            return
        }
        // A new tab joins the window's workspace and services: updating it saves this tab too.
        let name = groupWorkspaceName
        services.windows.openTab(at: location, in: self)?.workspaceName = name
    }

    @objc func sidebarModeChanged(_ sender: NSToolbarItemGroup) {
        let tree = sender.selectedIndex == 1
        if tree != services.preferences.sidebarShowsTree { services.preferences.sidebarShowsTree = tree }
        if split.splitViewItems.first?.isCollapsed == true { split.toggleSidebar(nil) }
    }

    /// A server's files were let go: panes showing them go home.
    @objc private func serverDisconnected(_ notification: Notification) {
        guard !isClosed, let id = notification.userInfo?["serverID"] as? String else { return }
        for p in allPanes where services.remote.copies.server(containing: p.location)?.server.id == id || p.location.lexicallyStandardized == services.remote.copies.top(of: id).lexicallyStandardized {
            let folder = WaitingFolder(path: p.location.path, mode: p.browser.mode.rawValue, server: id)
            go(.folder(services.homeFolder), in: p)
            // Kept for its server folder, so updating a workspace (or the session) doesn't lose it.
            p.waiting = folder
        }
    }

    /// Every window's switch follows the setting (it's the same for all of them).
    @objc private func sidebarModePrefChanged() {
        toolbarItems.sidebarMode?.selectedIndex = services.preferences.sidebarShowsTree ? 1 : 0
        updateHeaders()
    }

    @objc func viewModeChanged(_ sender: NSToolbarItemGroup) {
        browser.setViewMode(sender)
        syncViewModeItem()
    }

    /// Points the toolbar's view switcher at the current mode.
    func syncViewModeItem() {
        if let item = toolbarItems.viewMode { configureViewModeItem(item) }
    }

    /// Keeps the toolbar's view switcher in sync when ⌘1–⌘5 change the mode.
    @objc func syncViewMode(_ sender: Any?) {
        browser.setViewMode(sender)
        syncViewModeItem()
    }

    // MARK: - Window

    private var remembersWindowFrame = false

    func windowDidMove(_ notification: Notification) { rememberWindowFrame() }

    func windowDidResize(_ notification: Notification) { rememberWindowFrame() }

    private func rememberWindowFrame() {
        guard remembersWindowFrame, !isClosed, let window else { return }
        services.windowSession.rememberFrame(of: window)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if let drag = tabFileDrag { endTabPreview(drag: drag.sequence) }
        services.windowSession.windowWillClose(self)
        return true
    }

    func windowWillClose(_ notification: Notification) {
        transfersPanel?.close()
        transfersPanel = nil
        publishSheet?.closeSheet()
        selectedFilesSheet?.stop()
        imageComparison.close()
        guard !isClosed else { return }
        if let drag = tabFileDrag { endTabPreview(drag: drag.sequence) }
        services.windowSession.windowWillClose(self)
        navigationGestures.cancel()
        cancelHiddenSideRestore()
        isClosed = true
        stopObservingChanges()
        pathBar.stopBackgroundWork()
        split.sidebar.stopBackgroundWork()
        split.inspector.stopPreviewing()
        stopClipboardMonitoring()
        allPanes.forEach { $0.stopBackgroundWork() }
        onClose?()
    }

    func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? {
        (NSApp.delegate as? AppDelegate)?.undoManager
    }

    func windowDidBecomeKey(_ notification: Notification) {
        services.windowSession.windowBecameKey(self)
        if !isClosed, clipboardMonitoring == nil { clipboardMonitoring = services.clipboard.monitor() }
        services.clipboard.refresh()
        // What's there may have changed while we were away: it's read again in the background, and the sidebar follows.
        services.places.refresh()
        split.sidebar.reload()
        // Catch commits, checkouts and edits made in other apps while we were in the background (tags in Finder too).
        for p in panes { services.git.invalidate(containing: p.location) }
        panes.forEach { $0.browser.rereadTags() }
        split.sidebar.refreshDiskSpace()
        panes.forEach { $0.browser.refreshVolumeSpaceIfVisible() }
    }

    func windowDidChangeOcclusionState(_ notification: Notification) {
        guard !isClosed else { return }
        split.sidebar.refreshDiskSpace()
        panes.forEach { $0.browser.refreshVolumeSpaceIfVisible() }
    }

    func windowDidResignKey(_ notification: Notification) {
        navigationGestures.cancel()
        stopClipboardMonitoring()
    }

    private func stopClipboardMonitoring() {
        if let clipboardMonitoring { services.clipboard.stopMonitoring(clipboardMonitoring) }
        clipboardMonitoring = nil
    }

    @objc private func gitStatusChanged(_ notification: Notification) {
        updateGitChrome()
        split.inspector.gitStatusChanged(notification)
    }

    @objc private func gitIntegrationChanged() {
        updateGitChrome()
        split.inspector.gitIntegrationChanged()
    }

    /// Branch pill after the repository's crumb: from the last status, or straight from HEAD until it arrives.
    func updateGitChrome() {
        let shown = (browser.mode == .columns ? pane.columnLocation : nil) ?? location
        updateGitChrome(on: pathBar, destination: destination, location: shown)
        for p in panes where !p.host.pathBar.isEditing {
            let url = (p.browser.mode == .columns ? p.columnLocation : nil) ?? p.location
            updateGitChrome(on: p.host.pathBar, destination: p.destination, location: url)
        }
    }

    func updateGitChrome(on bar: PathBar, destination: Destination, location: URL) {
        let store = services.git
        guard case .folder = destination, let repository = store.repository(containing: location) else {
            bar.gitRoot = nil
            bar.branchPill.model = nil
            return
        }
        bar.gitRoot = repository.root
        bar.branchPill.model = store.snapshot(for: repository.root).map(GitBranchPill.Model.init)
            ?? GitBranchPill.Model(placeholderFor: repository)
    }

    func privacyChanged() {
        allPanes.forEach { $0.browser.privacyChanged() }
        services.index.refreshConfig()
        services.startContentIndexing()
    }

    /// The workspace this tab was opened from or saved as: Window ▸ Workspaces can update it, and opening it again
    /// brings this window forward. Use `groupWorkspaceName` for the window as a whole.
    var workspaceName: String?

    /// Closed: a workspace still connecting leaves it alone.
    private var clipboardMonitoring: UUID?
    private(set) var isClosed = false

    isolated deinit { stopClipboardMonitoring() }

    @objc private func cloudStatusChanged() {
        guard split.splitViewItems.last?.isCollapsed == false else { return }
        refreshPanels()
    }

    func refreshPanels() {
        guard !isClosed else { return }
        syncViewModeItem()
        refreshStatus()
        refreshInspector()
    }

    @objc private func transfersChanged() {
        guard !isClosed, panes.contains(where: { $0.browser.serverKind != nil }) else { return }
        refreshStatus()
    }

    func refreshStatus() {
        guard !isClosed else { return }
        var status = browser.footer
        if !status.showsProgress, case .scanning(let items) = services.index.phase {
            status.details += (status.details.isEmpty ? "" : "  ·  ") + String(localized: "Indexing \(items) items…", comment: "plural")
        }
        split.status.show(status, for: isDualPane ? nil : browser)
        // Two panes: each shows its own counts under its list; the shared bar would sit across both.
        split.status.isHidden = isDualPane
        for p in panes { updatePaneStatus(p) }
    }

    func updatePaneStatus(_ owner: Pane) {
        guard isDualPane else { return owner.host.setStatus(nil) }
        owner.host.setStatus(owner.browser.footer(searchSummary: owner.search.summary))
    }

    private func refreshInspector() {
        let folder: FileEntry? = { if case .folder = destination { return pane.folderEntry } else { return nil } }()
        let browser = browser
        split.inspector.projectView.onShowGitChanges = { [weak self] in self?.showGitChanges(in: $0, filter: $1) }
        split.inspector.onShowFolder = { [weak self] folder, item in self?.navigate(to: folder, select: item) }
        split.inspector.onOpenFolder = { [weak self] folder in self?.openFolder(folder) }
        split.inspector.onOpenContainer = { [weak self] id in self?.openContainer(id) }
        // A hidden Inspector reads nothing about the selection; shown again, it catches up.
        let isShowing = !split.inspectorItem.isCollapsed
        let inspector = split.inspector
        inspector.onCalculateSize = nil
        if isShowing {
            let selected = browser.selectedEntries
            let items = selected.isEmpty ? [folder].compactMap { $0 } : selected
            if let calculation = browser.sizeCalculation(for: items) {
                inspector.onCalculateSize = { [weak self, weak browser] in
                    guard let self, let browser, !isClosed, self.browser === browser, !split.inspectorItem.isCollapsed else { return }
                    calculation.perform(in: browser)
                }
            }
            inspector.isSizePending = { [weak browser] url in browser?.sizer.isPending(url) == true }
            inspector.show(entries: selected, folder: folder,
                                 folderSize: { url in browser.folderSize(url, request: true, askedBy: .inspector) },
                                 canMeasure: { entry in browser.canMeasure(entry) })
        }
        // What it shows no more, in this pane or the other, it asks nothing about any more.
        let shown = isShowing ? Set(split.inspector.shownURLs) : []
        for pane in allPanes { pane.browser.inspectorShows(pane.browser === browser ? shown : []) }
    }
}


extension BrowserWindowController: NSMenuItemValidation {
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(performCustomAction(_:)):
            guard let id = services.shortcuts.registeredAction(item) else { return false }
            return actionBrowser?.canRunAction(id) == true
        case #selector(manageActionCommands(_:)): return !isClosed && window?.attachedSheet == nil
        case #selector(syncViewMode(_:)):
            item.state = item.tag == browser.effectiveMode.rawValue ? .on : .off
            return BrowserViewMode(rawValue: item.tag).map(browser.supportsMode) ?? false
        case #selector(goBack(_:)): return pane.history.canGo(.back)
        case #selector(goForward(_:)): return pane.history.canGo(.forward)
        case #selector(toggleDualPane(_:)):
            item.state = isDualPane ? .on : .off
            return canChangeSides
        case #selector(toggleFolderTree(_:)):
            item.state = services.preferences.sidebarShowsTree ? .on : .off
            return true
        case #selector(focusOtherPane(_:)):
            return isDualPane && canChangeSides
        case #selector(swapPanes(_:)):
            return isDualPane && canChangeTabs
        case #selector(showGitChanges(_:)): return canShowGitChanges(item)
        case #selector(compareSelectedFiles(_:)):
            return canComparePanes && SelectedFilePair(panes: panes) != nil
        case #selector(compareImages(_:)):
            return canComparePanes && ImageComparisonPanel.Pair(panes: panes) != nil
        case #selector(compareWithOtherPane(_:)):
            return canComparePanes && (paneFolders != nil || publishPair != nil)
        case #selector(ejectVolume(_:)):
            return !ejectTargets.isEmpty
        case #selector(askStrata(_:)):
            return canAskStrata
        case #selector(copyToOtherPane(_:)), #selector(moveToOtherPane(_:)):
            guard !isClosed, isDualPane, let other = panes.first(where: { $0 !== pane }), case .folder = other.destination,
                  let target = other.browser.displayedDirectory,
                  OtherPaneTransfer.route(into: target, copies: services.copies, servers: services.remote.copies) != .refused else { return false }
            return !browser.selectedURLs.isEmpty
        case #selector(closeBrowserWindow(_:)), #selector(showNextPaneTab(_:)), #selector(showPreviousPaneTab(_:)),
             #selector(moveTabToOtherPane(_:)):
            return validateTabCommand(item) ?? false
        case #selector(goToEnclosingFolder(_:)):
            return destination != .computer
        default: return true
        }
    }
}
