import AppKit
import StrataTheme
import CryptoKit
import Security
@testable import Strata
@testable import StrataActions
@testable import StrataAI
@testable import StrataConnections
@testable import StrataDev
@testable import StrataFiles
@testable import StrataQueue
@testable import StrataModel
@testable import StrataSearch

/// A window's services of its own: preferences, saved state, a pasteboard, server credentials and containers that
/// refuse everything, so nothing reaches the app's or a live connection.
@MainActor final class IndependentEnvironment {
    let state: TestTree
    let storage: SecureStorage.Context
    let services: BrowserServices
    var preferences: Prefs { services.preferences }
    var defaults: UserDefaults { preferences.defaults }

    init(directories: DirectoryReader? = nil, preferences supplied: Prefs? = nil, windows: BrowserWindows = .headless,
         mediaDetailsReader: @escaping MediaDetails.Reader = MediaDetails.read,
         folderSizes: @escaping FolderSizer.Reader = FolderSizer.measureFolder,
         indexedFolders: (home: URL, applications: URL)? = nil,
         volumeSpace: VolumeCapacityCache? = nil,
         readPlaces: @escaping PlaceChecks.Read = PlaceChecks.read,
         containerStore: ContainerStore = ContainerStore(),
         cloudFolders: @escaping @Sendable () async -> [CloudFolder] = { [] },
         cloudProgress: @escaping ProgressFeed.Subscribe = ProgressFeed.inactive,
         nearbyServers: @escaping @MainActor () -> NearbyBrowsing = NoNearbyServers.init,
         unmount: @escaping VolumeEjector.Unmount = VolumeEjector.refuseToUnmount,
         ejectPatience: @escaping VolumeEjector.Patience = VolumeEjector.waitBeforeGivingUp,
         ejectFailed: @escaping VolumeEjector.Report = { _, _ in },
         workspaceNotifications: NotificationCenter = NotificationCenter(), homeFolder: URL = Places.home,
         git: GitStatusStore? = nil,
         connector: RemoteConnector = RemoteConnector { _, _ in throw RemoteError.unknownServer },
         mounter: ServerMounter = .unavailable,
         showSetting: @escaping @MainActor (SettingID) -> Void = { _ in },
         showSettingsPage: @escaping @MainActor (SettingsPage) -> Void = { _ in },
         actionTargets: ActionTargets = .unavailable, actionRunner: ActionRunner = .unavailable) throws {
        state = try TestTree()
        let preferences = try supplied ?? Prefs.isolated()
        preferences.showIconPreviews = false
        storage = SecureStorage.Context(directory: state.url("state"), caches: state.url("cache"),
                                        key: SymmetricKey(size: .bits256))
        let credentials = RemoteKeychain(access: KeychainAccess(
            copy: { _ in (errSecItemNotFound, nil) }, add: { _ in errSecNotAvailable },
            update: { _, _ in errSecNotAvailable }, delete: { _ in errSecItemNotFound }))
        let containers = ContainerFiles(copies: ContainerCopyStore(root: state.url("containers")),
            readListing: { _, _ in throw ContainerAPIError.notFound },
            readFile: { _, _, _, _ in throw ContainerAPIError.notFound },
            readTree: { _, _, _, _ in throw ContainerAPIError.notFound })
        var makeIndex: (@MainActor (CopyProviders) -> FileIndex)?
        if let indexedFolders {
            let storage = storage
            makeIndex = { copies in
                FileIndex(storage: storage, copies: copies, preferences: preferences, folders: indexedFolders,
                          realPaths: FileIndex.realPathsHoweverLongTheyTake)
            }
        }
        services = BrowserServices.isolated(preferences: preferences, storage: storage, credentials: credentials,
            connector: connector,
            clipboard: Clipboard(pasteboard: .withUniqueName(), notifications: NotificationCenter()), mounter: mounter, containers: containers,
            containerStore: containerStore, windows: windows, directories: directories, volumeSpace: volumeSpace, mediaDetailsReader: mediaDetailsReader, folderSizes: folderSizes,
            readPlaces: readPlaces, unmount: unmount, ejectPatience: ejectPatience, ejectFailed: ejectFailed,
            workspaceNotifications: workspaceNotifications, homeFolder: homeFolder, cloudFolders: cloudFolders,
            cloudProgress: cloudProgress, nearbyServers: nearbyServers, git: git, makeIndex: makeIndex,
            showSetting: showSetting, showSettingsPage: showSettingsPage, actionTargets: actionTargets, actionRunner: actionRunner)
    }

    isolated deinit {
        services.clipboard.pasteboard.releaseGlobally()
    }
}

extension IndependentEnvironment {
    func settingsWindow(themes: UserThemes = UserThemes(besides: [.system] + ThemeCatalog.bundled)) -> SettingsWindowController {
        SettingsWindowController(preferences: preferences, userThemes: themes, tags: services.tags, actions: services.customActions, shortcuts: services.shortcuts)
    }
}
