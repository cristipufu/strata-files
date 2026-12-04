import AppKit
import StrataArchives

/// Services shared by a window and its panes. Production windows share one set; headless windows can own independent
/// preferences, transfers and visit history without changing AppKit's responder chain or presentation controllers.
@MainActor final class BrowserServices {
    static let shared = application()
    let expandedFolderBudget = FolderWatchers.Budget()

    private static func application() -> BrowserServices {
        let ejectFailures = EjectFailureAlerts()
        return BrowserServices(transfers: .shared, visits: .shared, windows: .native, windowTabbingIdentifier: "dev.strata.browser", remote: .shared,
                               containers: .shared, containerStore: .shared, clipboard: .shared,
                               unmount: VolumeEjector.unmountAndEject, ejectPatience: VolumeEjector.waitBeforeGivingUp,
                               ejectFailed: { ejectFailures.present($0, in: $1) },
                               workspaceNotifications: NSWorkspace.shared.notificationCenter, homeFolder: Places.home,
                               cloudFolders: CloudFolders.discover, tags: .shared, cloud: .shared, index: .shared,
                               contentIndex: .shared, showSetting: SettingsWindowController.present,
                               showSettingsPage: SettingsWindowController.presentPage)
    }

    /// Build an independent environment as a unit. Its queue, History, providers and preferences agree from birth;
    /// callers supply external services explicitly so a fixture never silently borrows a native connection or clipboard.
    static func isolated(preferences: Prefs, storage: SecureStorage.Context, credentials: RemoteKeychain,
                         connector: RemoteConnector, clipboard: Clipboard,
                         containers: ContainerFiles? = nil, containerStore: ContainerStore = ContainerStore(),
                         windows: BrowserWindows = .headless, directories: DirectoryReader? = nil, volumeSpace: VolumeCapacityCache? = nil,
                         mediaReader: @escaping MediaInfoLoader.Reader = MediaInfoLoader.read,
                         mediaDetailsReader: @escaping MediaDetails.Reader = ArchiveMetadata.readDetails,
                         mediaAnalysis: MediaAnalysisReader = MediaAnalysisReader(),
                         folderSizes: @escaping FolderSizer.Reader = FolderSizer.measureFolder,
                         readPlaces: @escaping PlaceChecks.Read = PlaceChecks.read,
                         unmount: @escaping VolumeEjector.Unmount = VolumeEjector.refuseToUnmount,
                         ejectPatience: @escaping VolumeEjector.Patience = VolumeEjector.waitBeforeGivingUp,
                         ejectFailed: @escaping VolumeEjector.Report = { _, _ in },
                         workspaceNotifications: NotificationCenter = NotificationCenter(), homeFolder: URL = Places.home,
                         cloudFolders: @escaping @Sendable () async -> [CloudFolder] = { [] },
                         git: GitStatusStore? = nil,
                         makeIndex: (@MainActor (CopyProviders) -> FileIndex)? = nil,
                         showSetting: @escaping @MainActor (SettingID) -> Void = { _ in },
                         showSettingsPage: @escaping @MainActor (SettingsPage) -> Void = { _ in }) -> BrowserServices {
        let remote = RemoteServices(preferences: preferences, credentials: credentials,
                                    copyRoot: storage.caches.appending(path: "Servers"), connector: connector)
        let containers = containers ?? ContainerFiles(copies: ContainerCopyStore(root: storage.caches.appending(path: "Containers")))
        let copies = CopyProviders(servers: remote.files, containers: containers)
        let history = OperationLog(storage: storage, copies: copies)
        let transfers = TransferQueue(preferences: preferences, history: history, copies: copies)
        // An index of the caller's own making, over the copies these services use.
        let index = makeIndex?(copies)
        return configured(transfers: transfers, visits: Frecency(preferences: preferences.defaults), windows: windows,
                          remote: remote, containers: containers, containerStore: containerStore, clipboard: clipboard,
                          directories: directories, volumeSpace: volumeSpace, mediaReader: mediaReader, mediaDetailsReader: mediaDetailsReader, mediaAnalysis: mediaAnalysis,
                          folderSizes: folderSizes, readPlaces: readPlaces, unmount: unmount, ejectPatience: ejectPatience,
                          ejectFailed: ejectFailed, workspaceNotifications: workspaceNotifications, homeFolder: homeFolder, cloudFolders: cloudFolders,
                          git: git, index: index, showSetting: showSetting, showSettingsPage: showSettingsPage)
    }

    /// Explicit composition for custom providers and readers. The queue is the sole owner of preferences, History
    /// and copy routing; constructing a window never reconfigures an existing queue or its active jobs.
    static func configured(transfers: TransferQueue, visits: Frecency, windows: BrowserWindows,
                           remote: RemoteServices, containers: ContainerFiles, containerStore: ContainerStore,
                           clipboard: Clipboard, directories: DirectoryReader? = nil,
                           volumeSpace: VolumeCapacityCache? = nil,
                           remoteBrowsing: RemoteBrowsing? = nil,
                           mediaReader: @escaping MediaInfoLoader.Reader = MediaInfoLoader.read,
                           mediaDetailsReader: @escaping MediaDetails.Reader = ArchiveMetadata.readDetails,
                           mediaAnalysis: MediaAnalysisReader = MediaAnalysisReader(),
                           folderSizes: @escaping FolderSizer.Reader = FolderSizer.measureFolder,
                           readPlaces: @escaping PlaceChecks.Read = PlaceChecks.read,
                           unmount: @escaping VolumeEjector.Unmount = VolumeEjector.refuseToUnmount,
                           ejectPatience: @escaping VolumeEjector.Patience = VolumeEjector.waitBeforeGivingUp,
                           ejectFailed: @escaping VolumeEjector.Report = { _, _ in },
                           workspaceNotifications: NotificationCenter = NotificationCenter(), homeFolder: URL = Places.home,
                           thumbnails: FileThumbnails? = nil, itemInfo: ItemInfoLoader? = nil,
                           cloudFolders: @escaping @Sendable () async -> [CloudFolder] = { [] },
                           openContainer: (@MainActor @Sendable (String) async throws -> URL)? = nil,
                           tags: TagStore? = nil, cloud: CloudStore? = nil, git: GitStatusStore? = nil,
                           index: FileIndex? = nil, contentIndex: SemanticIndex? = nil,
                           showSetting: @escaping @MainActor (SettingID) -> Void = { _ in },
                           showSettingsPage: @escaping @MainActor (SettingsPage) -> Void = { _ in }) -> BrowserServices {
        BrowserServices(transfers: transfers, visits: visits, directories: directories, windows: windows,
                        volumeSpace: volumeSpace, remote: remote, remoteBrowsing: remoteBrowsing,
                        containers: containers, containerStore: containerStore, clipboard: clipboard,
                        mediaReader: mediaReader, mediaDetailsReader: mediaDetailsReader, mediaAnalysis: mediaAnalysis, folderSizes: folderSizes,
                        readPlaces: readPlaces, unmount: unmount, ejectPatience: ejectPatience, ejectFailed: ejectFailed,
                        workspaceNotifications: workspaceNotifications, homeFolder: homeFolder, thumbnails: thumbnails, itemInfo: itemInfo,
                        cloudFolders: cloudFolders, openContainer: openContainer, tags: tags, cloud: cloud, git: git,
                        index: index, contentIndex: contentIndex, showSetting: showSetting, showSettingsPage: showSettingsPage)
    }

    let preferences: Prefs
    let showSetting: @MainActor (SettingID) -> Void
    let showSettingsPage: @MainActor (SettingsPage) -> Void
    lazy var workspaces = Workspaces(services: self)
    lazy var windowSession = WindowSession(services: self)
    lazy var connectionSettings = ServerConnectionSettings(preferences: preferences)
    lazy var savedSearches = SavedSearches(preferences: preferences)
    lazy var folderViews = FolderViewSettings(preferences: preferences)
    lazy var viewOptions = ViewOptionsWindowController(settings: folderViews)
    lazy var previews = PreviewCoordinator(preferences: preferences, directories: directories, copies: copies,
                                          thumbnails: thumbnails, clipboard: clipboard, media: mediaAnalysis, openFile: windows.openFile,
                                          presentPanel: windows.preview)

    let transfers: TransferQueue
    let files: FileCommands
    let visits: Frecency
    let places: PlaceChecks
    let volumeEjector: VolumeEjector
    /// Where macOS says disks come and go.
    let workspaceNotifications: NotificationCenter
    let homeFolder: URL
    let folderNames: FolderNames
    let remoteEditors: RemoteEditWindows
    let remote: RemoteServices
    let remoteBrowsing: RemoteBrowsing
    let containers: ContainerFiles
    let containerStore: ContainerStore
    let copies: CopyProviders
    let clipboard: Clipboard
    lazy var fileServiceMenus = FileServiceMenus()
    let cloudFolders: @Sendable () async -> [CloudFolder]
    let openContainer: @MainActor @Sendable (String) async throws -> URL
    let directories: DirectoryReader
    let mediaReader: MediaInfoLoader.Reader
    let mediaDetailsReader: MediaDetails.Reader
    let mediaAnalysis: MediaAnalysisReader
    let folderSizes: FolderSizer.Reader
    let thumbnails: FileThumbnails
    let itemInfo: ItemInfoLoader
    let volumeSpace: VolumeCapacityCache
    let windows: BrowserWindows
    let windowTabbingIdentifier: NSWindow.TabbingIdentifier
    let tags: TagStore
    let cloud: CloudStore
    let git: GitStatusStore
    private var gitIntegrationObserver: NSObjectProtocol?
    let index: FileIndex
    let contentIndex: SemanticIndex
    var statuses: FileStatuses { FileStatuses(tags: tags, cloud: cloud, git: git) }

    private init(transfers: TransferQueue, visits: Frecency, directories: DirectoryReader? = nil, windows: BrowserWindows,
                 windowTabbingIdentifier: NSWindow.TabbingIdentifier = UUID().uuidString, volumeSpace: VolumeCapacityCache? = nil,
                 remote: RemoteServices, remoteBrowsing: RemoteBrowsing? = nil,
                 containers: ContainerFiles, containerStore: ContainerStore, clipboard: Clipboard,
                 mediaReader: @escaping MediaInfoLoader.Reader = MediaInfoLoader.read,
                 mediaDetailsReader: @escaping MediaDetails.Reader = ArchiveMetadata.readDetails,
                 mediaAnalysis: MediaAnalysisReader = MediaAnalysisReader(),
                 folderSizes: @escaping FolderSizer.Reader = FolderSizer.measureFolder,
                 readPlaces: @escaping PlaceChecks.Read = PlaceChecks.read,
                 unmount: @escaping VolumeEjector.Unmount, ejectPatience: @escaping VolumeEjector.Patience,
                 ejectFailed: @escaping VolumeEjector.Report, workspaceNotifications: NotificationCenter, homeFolder: URL,
                 thumbnails: FileThumbnails? = nil, itemInfo: ItemInfoLoader? = nil,
                 cloudFolders: @escaping @Sendable () async -> [CloudFolder] = { [] },
                 openContainer: (@MainActor @Sendable (String) async throws -> URL)? = nil,
                 tags: TagStore? = nil, cloud: CloudStore? = nil, git: GitStatusStore? = nil, index: FileIndex? = nil,
                 contentIndex: SemanticIndex? = nil, showSetting: @escaping @MainActor (SettingID) -> Void,
                 showSettingsPage: @escaping @MainActor (SettingsPage) -> Void) {
        self.preferences = transfers.preferences
        self.showSetting = showSetting
        self.showSettingsPage = showSettingsPage
        self.transfers = transfers
        self.files = FileCommands(transfers: transfers)
        self.visits = visits
        let places = PlaceChecks(preferences: transfers.preferences, visits: visits, workspace: workspaceNotifications, read: readPlaces)
        self.places = places
        self.volumeEjector = VolumeEjector(places: places, workspace: workspaceNotifications, unmount: unmount,
                                           patience: ejectPatience, report: ejectFailed)
        self.workspaceNotifications = workspaceNotifications
        self.homeFolder = homeFolder
        self.folderNames = FolderNames(read: FolderNames.read)
        self.remote = remote
        remoteEditors = RemoteEditWindows(remote: remote, storage: transfers.history.storage)
        self.remoteBrowsing = remoteBrowsing ?? remote.browsing
        self.containers = containers
        self.containerStore = containerStore
        self.copies = transfers.copies
        self.clipboard = clipboard
        self.cloudFolders = cloudFolders
        self.openContainer = openContainer ?? { id in
            guard let engine = containerStore.engine, let container = containerStore.container(id: id) else { throw ContainerAPIError.notFound }
            return try await containers.open(container, on: engine)
        }
        self.directories = directories ?? DirectoryReader(copies: self.copies)
        self.mediaReader = mediaReader
        self.mediaAnalysis = mediaAnalysis
        self.folderSizes = folderSizes
        let mediaReads = WorkAllowance(limit: 2)
        self.mediaDetailsReader = { url, type in
            await mediaReads.run { await mediaDetailsReader(url, type) } ?? MediaDetails()
        }
        let tags = tags ?? TagStore(preferences: transfers.preferences, copies: transfers.copies)
        self.tags = tags
        self.thumbnails = thumbnails ?? FileThumbnails(copies: self.copies, containerStore: containerStore, tags: tags)
        self.itemInfo = itemInfo ?? ItemInfoLoader(copies: self.copies, containerStore: containerStore, mediaReader: mediaReader)
        self.volumeSpace = volumeSpace ?? VolumeCapacityCache(reader: VolumeSpaceReader(), workspace: workspaceNotifications)
        self.windows = windows
        self.windowTabbingIdentifier = windowTabbingIdentifier
        // An environment of its own reads its own: unstarted indexes in its History's storage, and stores no other window
        // shares.
        self.cloud = cloud ?? CloudStore()
        let gitWanted = transfers.preferences.gitIntegration && GitRunner.isAvailable
        let git = git ?? GitStatusStore(isEnabled: gitWanted)
        git.isEnabled = gitWanted
        self.git = git
        gitIntegrationObserver = transfers.preferences.notifications.addObserver(
            forName: .gitIntegrationChanged, object: transfers.preferences, queue: .main) { [weak git, preferences = transfers.preferences] _ in
            MainActor.assumeIsolated { git?.isEnabled = preferences.gitIntegration && GitRunner.isAvailable }
        }
        self.index = index ?? FileIndex(storage: transfers.history.storage, copies: transfers.copies,
                                        preferences: transfers.preferences)
        self.contentIndex = contentIndex ?? SemanticIndex(configuration: .init(roots: [], storage: transfers.history.storage))
        NotificationCenter.default.addObserver(self, selector: #selector(capacityIndexChanged(_:)), name: .indexDidChange, object: self.index)
        NotificationCenter.default.addObserver(self, selector: #selector(capacityDeletionFinished(_:)), name: FileCommands.deletionDidFinishNotification, object: files)
        NotificationCenter.default.addObserver(self, selector: #selector(capacityOperationChanged(_:)), name: .operationLogChanged, object: transfers.history)
    }

    @objc private func capacityIndexChanged(_ notification: Notification) {
        let changes = notification.userInfo?[FileIndex.changesKey] as? IndexChanges ?? .all
        if changes.affectsCapacity { volumeSpace.refreshObserved(changedPaths: changes.pathsAffectingCapacity) }
    }

    @objc private func capacityDeletionFinished(_ notification: Notification) {
        guard let urls = notification.userInfo?[FileCommands.deletionURLsKey] as? [URL] else { return }
        let paths = urls.count <= IndexChanges.pathLimit ? Set(urls.map(\.path)) : nil
        volumeSpace.refreshObserved(changedPaths: paths, after: .completedOperation)
    }

    @objc private func capacityOperationChanged(_ notification: Notification) {
        guard let entry = notification.userInfo?[OperationLog.changedEntryKey] as? OperationLog.Entry else { return }
        volumeSpace.refreshObserved(changedPaths: entry.affectedPaths(limit: IndexChanges.pathLimit), after: .completedOperation)
    }

    isolated deinit {
        if let gitIntegrationObserver { preferences.notifications.removeObserver(gitIntegrationObserver) }
    }
}
