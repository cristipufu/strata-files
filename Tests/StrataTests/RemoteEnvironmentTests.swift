import AppKit
import Security
import Synchronization
import Testing
@testable import Strata
@testable import StrataAI
@testable import StrataConnections
@testable import StrataDev
@testable import StrataFiles
@testable import StrataQueue
@testable import StrataModel
@testable import StrataSearch

struct RemoteEnvironmentTests {
    nonisolated private final class Backend: RemoteBackend {
        private let closes = Mutex(0)
        private let reads = Mutex<[String]>([])
        private let homeFolder: @Sendable () async throws -> String
        private let listing: @Sendable (String) async throws -> [ListedEntry]

        init(home: @escaping @Sendable () async throws -> String = { "/" },
             listing: @escaping @Sendable (String) async throws -> [ListedEntry] = { _ in [] }) {
            homeFolder = home
            self.listing = listing
        }

        var requests: [String] { reads.withLock { $0 } }
        var closeCount: Int { closes.withLock { $0 } }
        var isAlive: Bool { closeCount == 0 }
        func close() { closes.withLock { $0 += 1 } }
        func home() async throws -> String {
            reads.withLock { $0.append(".") }
            return try await homeFolder()
        }
        func list(_ path: String) async throws -> [ListedEntry] {
            reads.withLock { $0.append(path) }
            return try await listing(path)
        }
        func kind(of path: String) async throws -> RemoteItemKind? { nil }
        func download(_ path: String, to destination: URL, limit: Int64, progress: @escaping @Sendable (Int64) -> Void, stop: StopFlag) async throws { throw RemoteError.unknownServer }
        func upload(_ source: URL, to path: String, modified: Date?, progress: @escaping @Sendable (Int64) -> Void, stop: StopFlag) async throws { throw RemoteError.unknownServer }
        func makeFolder(_ path: String) async throws { throw RemoteError.unknownServer }
        func rename(_ path: String, to newPath: String) async throws { throw RemoteError.unknownServer }
        func remove(_ path: String, progress: RemoteChangeProgress) async throws { throw RemoteError.unknownServer }
    }

    nonisolated private final class Network: Sendable {
        let backend = Backend()
        let logins = Mutex<[(RemoteServer, String?)]>([])
        let deletions = Mutex<[String]>([])
        var connector: RemoteConnector {
            RemoteConnector { server, secret in
                self.logins.withLock { $0.append((server, secret)) }
                return self.backend
            }
        }
        func credentials(_ secret: String) -> RemoteKeychain {
            RemoteKeychain(access: KeychainAccess(copy: { _ in (errSecSuccess, Data(secret.utf8) as CFData) },
                add: { _ in errSecSuccess }, update: { _, _ in errSecSuccess }, delete: { query in
                    let account = (query as NSDictionary)[kSecAttrAccount] as? String ?? ""
                    self.deletions.withLock { $0.append(account) }
                    return errSecSuccess
                }))
        }
    }

    private final class Environment {
        let testEnvironment: IndependentEnvironment

        let preferences: Prefs
        let network = Network()
        let remote: RemoteServices
        let services: BrowserServices

        init(_ tree: TestTree, folder: String, notifications: NotificationCenter, saved: [RemoteServer] = [],
             reader: DirectoryReader? = DirectoryReader { _, _, _ in [] }, windows: BrowserWindows = .headless) throws {
            preferences = try Prefs.isolated()
            preferences.defaults.set(try JSONEncoder().encode(saved), forKey: "remoteServers")
            preferences.showIconPreviews = false
            testEnvironment = try IndependentEnvironment(preferences: preferences)
            remote = RemoteServices(preferences: preferences, credentials: network.credentials(folder),
                copyRoot: tree.url(folder + "/cache"), connector: network.connector, notifications: notifications)
            let storage = SecureStorage.Context(directory: tree.url(folder + "/state"), caches: tree.url(folder + "/state/Caches"), key: nil)
            let copies = CopyProviders(servers: remote.files, containers: testEnvironment.services.containers)
            services = BrowserServices.configured(
                transfers: TransferQueue(preferences: preferences, history: OperationLog(storage: storage, copies: copies),
                                         copies: copies),
                visits: Frecency(preferences: preferences.defaults),
                windows: windows,
                remote: remote,
                containers: testEnvironment.services.containers,
                containerStore: testEnvironment.services.containerStore,
                clipboard: testEnvironment.services.clipboard,
                directories: reader)
        }

        func connectionSheet(editing: SavedConnection? = nil) -> ConnectToServerController {
            ConnectToServerController(editing: editing, settings: services.connectionSettings, shares: remote.shares,
                                      mounts: ServerMountSession(mounter: .unavailable), connections: remote.connections, sshHosts: { [] })
        }
    }

    private func server(_ id: String = UUID().uuidString, name: String) -> RemoteServer {
        RemoteServer(id: id, kind: .s3, name: name, host: "fixture.invalid", bucket: "fixture",
                     region: "eu-west-1", accessKeyID: "FIXTUREKEY", pathStyle: false)
    }

    // MARK: - SFTP starting folders

    @Test func remoteEditorsReopenOnlyTheExactNameAndReleaseACancelledDraft() throws {
        _ = NSApplication.shared
        let tree = try TestTree(), owner = try RemoteServer.sftp(from: "fixture.invalid").get()
        var shown: [NSWindow] = [], windows = BrowserWindows.headless
        windows.show = { shown.append($0) }
        let env = try Environment(tree, folder: "drafts", notifications: NotificationCenter(), saved: [owner], windows: windows)
        let editors = env.services.remoteEditors, editor = tree.url("Example.app")
        let cancel = try #require(editors.open(server: owner, path: "/Café", editor: editor, origin: { true }))
        #expect(editors.open(server: owner, path: "/Café", editor: editor, origin: { true }) == nil)
        let other = editors.open(server: owner, path: "/Cafe\u{301}", editor: editor, origin: { true })
        defer { other?() }
        try #require(shown.count == 3)
        #expect(shown[0] === shown[1] && shown[1] !== shown[2])
        #expect(other != nil)
        cancel()
        let reopened = try #require(editors.open(server: owner, path: "/Café", editor: editor, origin: { true }))
        defer { reopened() }
        #expect(shown.last !== shown[0])
        cancel()
        #expect(editors.open(server: owner, path: "/Café", editor: editor, origin: { true }) == nil)
        #expect(env.network.logins.withLock { $0.isEmpty })
    }

    @Test func closingAnEditorDuringPresentationNeverStartsCheckout() throws {
        _ = NSApplication.shared
        let tree = try TestTree(), owner = try RemoteServer.sftp(from: "fixture.invalid").get()
        var windows = BrowserWindows.headless
        windows.show = { $0.close() }
        let env = try Environment(tree, folder: "drafts", notifications: NotificationCenter(), saved: [owner], windows: windows)
        let cancel = env.services.remoteEditors.open(server: owner, path: "/file", editor: tree.url("Example.app"), origin: { true })
        #expect(cancel == nil)
        #expect(env.network.logins.withLock { $0.isEmpty })
    }

    private func withConnectedServer(_ server: RemoteServer, using backend: Backend,
                                     check: @MainActor (BrowserServices) async throws -> Void) async throws {
        let environment = try IndependentEnvironment(connector: RemoteConnector { proposed, secret in
            #expect(proposed == server && secret == nil)
            return backend
        })
        defer { withExtendedLifetime(environment) {} }
        let remote = environment.services.remote
        let result: Result<Void, Error>
        do {
            let saved = try await remote.connections.connect(server).value
            try #require(saved == server)
            try await check(environment.services)
            #expect(backend.isAlive)
            result = .success(())
        } catch { result = .failure(error) }
        await remote.sessions.disconnect(server.id)
        try result.get()
        #expect(backend.closeCount == 1)
    }

    private func withTwoPanes(on server: RemoteServer, using backend: Backend,
                              check: @MainActor (BrowserWindowController, Pane, Pane) async throws -> Void) async throws {
        _ = NSApplication.shared
        try await withConnectedServer(server, using: backend) { services in
            let tree = try TestTree("left/", "right/")
            let window = BrowserWindowController(location: tree.url("left"), secondPane: tree.url("right"), services: services)
            defer { window.window?.close(); withExtendedLifetime(tree) {} }
            try #require(window.panes.count == 2)
            try await check(window, window.panes[0], window.panes[1])
        }
    }

    @Test(arguments: ["storagebox", "sftp://reader@127.0.0.1:2223"], ["", "/", "/home", "/home/project/files"])
    func sftpOpensTheStartingFolderWithoutListingItsParents(_ address: String, start: String) async throws {
        let server = try RemoteServer.sftpProfile(address: address, name: "", startFolder: start, editing: nil, saved: [])
        let path = start.isEmpty ? "/home" : start
        let backend = Backend(home: { "/home" }) { requested in
            guard requested == path else { throw SFTPError.status(SFTPError.permissionDenied, "Cannot list parent") }
            return [ListedEntry(name: "report.txt", kind: .file, size: 23, mode: 0o600, modified: nil, linkTarget: "")]
        }
        try await withConnectedServer(server, using: backend) { services in
            let remote = services.remote
            let opened = try await remote.browsing.open(server)
            let expected = RemoteCopies.url(forRemotePath: path, top: remote.copies.top(of: server.id))
            #expect(backend.requests.allSatisfy { $0 == "." || $0 == path })
            try #require(opened.fileViewKey == expected.fileViewKey)
            let listing = try await DirectoryLoader.load(opened, showHidden: false, copies: services.copies)
            #expect(listing.entries.map(\.name) == ["report.txt"])
            #expect(services.copies.isPlaceholder(expected.appending(path: "report.txt")))
            #expect(backend.requests == (start.isEmpty ? [".", path] : [path]))
        }
    }

    @Test func sftpUsesTheLoginDirectoryBelowASearchOnlyParent() async throws {
        let tree = try TestTree("parent/Team files/Reports/", "parent/neighbour.txt")
        defer { withExtendedLifetime(tree) {} }
        let parent = tree.url("parent"), home = tree.url("parent/Team files")
        let manager = FileManager.default
        try manager.setAttributes([.posixPermissions: 0o111], ofItemAtPath: parent.path)
        defer { try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent.path) }
        let client = try SFTPClient(executable: URL(fileURLWithPath: "/usr/libexec/sftp-server"),
                                    arguments: ["-R", "-d", home.path])
        defer { client.close() }
        let local = SFTPBackend(client: client)
        do {
            _ = try await local.list(parent.path)
            Issue.record("The fixture must deny listing the parent.")
        } catch let SFTPError.status(code, _) {
            try #require(code == SFTPError.permissionDenied)
        }

        // The system SFTP server is not confined. Pass only the fixture's directory through to it.
        let backend = Backend(home: { try await local.home() }) { path in
            guard path == home.path else { throw SFTPError.status(SFTPError.permissionDenied, "Outside the fixture") }
            return try await local.list(path)
        }
        let server = try RemoteServer.sftp(from: "storagebox").get()
        try await withConnectedServer(server, using: backend) { services in
            let remote = services.remote
            let opened = try await remote.browsing.open(server)
            #expect(RemoteCopies.remotePath(of: opened, top: remote.copies.top(of: server.id)) == home.path)
            let listing = try await DirectoryLoader.load(opened, showHidden: false, copies: services.copies)
            #expect(listing.entries.map(\.name) == ["Reports"])
            #expect(backend.requests == [".", home.path])
        }
    }

    @Test(arguments: [true, false])
    func reopeningAnSFTPFolderAfterItsCopyIsRemoved(byParentListing: Bool) async throws {
        let server = try RemoteServer.sftp(from: "storagebox/Team%20files").get()
        let backend = Backend()
        try await withConnectedServer(server, using: backend) { services in
            let remote = services.remote
            let opened = try await remote.browsing.open(server)
            let top = remote.copies.top(of: server.id)
            let cached = top.appending(path: "Team files", directoryHint: .isDirectory)
            try #require(opened.path == cached.path)
            if byParentListing {
                // A server can omit a folder from its parent's listing but still let us open it by name.
                await remote.files.refresh(top)
            } else {
                // A missing cache folder can go unnoticed until the next open, while its listing is fresh.
                try #require(rmdir(cached.path) == 0)
            }
            try #require(!FileManager.default.fileExists(atPath: opened.path))
            let reopened = try await remote.browsing.open(server)
            #expect(reopened == opened)
            #expect(FileManager.default.fileExists(atPath: reopened.path))
            let expected = byParentListing ? ["/Team files", "/", "/Team files"] : ["/Team files", "/Team files"]
            #expect(backend.requests == expected)
        }
    }

    @Test func cancellingOnePaneLeavesTheOtherFreeToOpenTheSameSFTPFolder() async throws {
        let server = try RemoteServer.sftp(from: "storagebox/home").get()
        let held = PreviewReadGate<[ListedEntry]>()
        let backend = Backend(listing: { _ in try await held.read() })
        try await withTwoPanes(on: server, using: backend) { window, left, right in
            let original = left.location
            let first = window.openServer(server, in: left)
            await held.waitUntilStarted()
            let second = window.openServer(server, in: right)
            left.opening.cancel()
            held.finish(.success([]))
            await first.value
            await second.value
            await right.browser.directoryReads.task?.value
            let remote = window.services.remote
            #expect(left.location.fileViewKey == original.fileViewKey)
            #expect(RemoteCopies.remotePath(of: right.location, top: remote.copies.top(of: server.id)) == "/home")
            #expect(backend.requests == ["/home"])
        }
    }

    @Test func aWorkspaceOpensItsSFTPFolderAndKeepsADeniedFolderWaiting() async throws {
        let server = try RemoteServer.sftp(from: "storagebox").get()
        let denied = SFTPError.status(SFTPError.permissionDenied, "Cannot list this folder")
        let backend = Backend(listing: { path in
            guard path == "/home/reports" else { throw denied }
            return []
        })
        try await withTwoPanes(on: server, using: backend) { window, left, right in
            let services = window.services, original = right.location
            let home = services.remote.copies.top(of: server.id).appending(path: "home")
            let reports = home.appending(path: "reports")
            let restricted = WaitingFolder(path: home.appending(path: "private").path, server: server.id)
            window.wait(left, for: WaitingFolder(path: reports.path, server: server.id))
            window.wait(right, for: restricted)
            let problems = await services.workspaces.showServerFolders(of: [window], connected: [server.id], using: services.remoteBrowsing)
            await left.browser.directoryReads.task?.value
            #expect(left.location.fileViewKey == reports.fileViewKey && left.waiting == nil)
            #expect(right.location.fileViewKey == original.fileViewKey && right.waiting == restricted)
            let problem = try #require(problems.first)
            #expect(problems.count == 1 && problem.contains(server.name) && problem.contains(RemoteFiles.message(for: denied)))
            #expect(backend.requests == ["/home/reports", "/home/private"])
        }
    }

    @Test(arguments: [SFTPError.noSuchFile, SFTPError.permissionDenied])
    func onlyAMissingSFTPStartFolderFallsBackToTheServerRoot(_ code: UInt32) async throws {
        let server = try RemoteServer.sftpProfile(address: "storagebox", name: "", startFolder: "/home/project",
                                                  editing: nil, saved: [])
        let failure = SFTPError.status(code, "Cannot open project")
        let backend = Backend(listing: { _ in throw failure })
        try await withConnectedServer(server, using: backend) { services in
            let remote = services.remote
            let top = remote.copies.top(of: server.id)
            if code == SFTPError.noSuchFile {
                let opened = try await remote.browsing.open(server)
                #expect(opened == top)
            } else {
                await #expect(throws: failure) { try await remote.browsing.open(server) }
            }
            #expect(backend.requests == ["/home/project"])
            let cachedNames = try FileManager.default.contentsOfDirectory(atPath: top.path)
            #expect(cachedNames.isEmpty)
        }
    }

    @Test func anSFTPListingCannotCreateItsCacheThroughAReplacedParent() async throws {
        let server = try RemoteServer.sftpProfile(address: "storagebox", name: "", startFolder: "/home/project",
                                                  editing: nil, saved: [])
        let held = PreviewReadGate<[ListedEntry]>()
        let backend = Backend(listing: { _ in try await held.read() })
        try await withConnectedServer(server, using: backend) { services in
            let remote = services.remote
            let outside = try TestTree("home/keep.txt")
            let before = outside.snapshot()
            let opening = Task { try await remote.browsing.open(server) }
            await held.waitUntilStarted()
            let parent = remote.copies.top(of: server.id).appending(path: "home")
            do {
                try FileManager.default.createSymbolicLink(at: parent, withDestinationURL: outside.url("home"))
            } catch {
                held.finish(.failure(error))
                _ = await opening.result
                throw error
            }
            held.finish(.success([]))
            await #expect(throws: CocoaError.self) { try await opening.value }
            #expect(outside.snapshot() == before)
            #expect(outside.text("home/keep.txt") == "home/keep.txt")
            #expect(backend.requests == ["/home/project"])
        }
    }

    // MARK: - Environment ownership

    private func views<T: NSView>(_ view: NSView, of type: T.Type) -> [T] {
        (view as? T).map { [$0] } ?? view.subviews.flatMap { views($0, of: type) }
    }

    private func items(_ sidebar: SidebarViewController) throws -> [SidebarItem] {
        let outline = try #require(views(sidebar.view, of: SidebarOutlineView.self).first { $0.dataSource === sidebar })
        return (0..<sidebar.outlineView(outline, numberOfChildrenOfItem: nil)).flatMap { index -> [SidebarItem] in
            guard let section = sidebar.outlineView(outline, child: index, ofItem: nil) as? SidebarSection,
                  section.id == "servers" else { return [] }
            return section.items
        }
    }

    @Test func defaultWindowReadersUseTheirRemoteEnvironmentWithoutAnOverride() async throws {
        let tree = try TestTree("left/keep", "right/keep"), center = NotificationCenter()
        let a = server(name: "Left"), b = server(a.id, name: "Right")
        let left = try Environment(tree, folder: "left", notifications: center, saved: [a], reader: nil)
        let right = try Environment(tree, folder: "right", notifications: center, saved: [b], reader: nil)
        let lt = try left.remote.copies.prepare(a), rt = try right.remote.copies.prepare(b)
        let before = tree.snapshot()
        #expect(left.services.copies.contains(lt) && !left.services.copies.contains(rt))
        #expect(right.services.copies.contains(rt) && !right.services.copies.contains(lt))
        #expect(try await left.services.directories.load(lt, showHidden: false, applications: .standard).entries.isEmpty)
        #expect(left.network.logins.withLock { $0.count } == 1)
        #expect(right.network.logins.withLock { $0.isEmpty })
        #expect(try await right.services.directories.load(rt, showHidden: false, applications: .standard).entries.isEmpty)
        #expect(right.network.logins.withLock { $0.count } == 1)
        #expect(left.network.logins.withLock { $0.map(\.0) } == [a])
        #expect(right.network.logins.withLock { $0.map(\.0) } == [b])
        await left.remote.sessions.disconnect(a.id)
        await right.remote.sessions.disconnect(b.id)
        withExtendedLifetime((left, right)) {}
        #expect(tree.snapshot() == before)
    }

    @Test func sidebarsAndFolderTreesKeepTheirServerStoreStatusAndNotifications() throws {
        let tree = try TestTree("left/keep", "right/keep"), center = NotificationCenter()
        let a = server(name: "Left"), b = server(a.id, name: "Right")
        let left = try Environment(tree, folder: "left", notifications: center, saved: [a])
        let right = try Environment(tree, folder: "right", notifications: center, saved: [b])
        defer { withExtendedLifetime((left, right)) {} }
        let ls = SidebarViewController(services: left.services), rs = SidebarViewController(services: right.services)
        let before = tree.snapshot()
        #expect(try items(ls).map(\.title) == ["Left"])
        #expect(try items(rs).map(\.title) == ["Right"])
        let rightItem = try #require(items(rs).first)
        let lt = try #require(ls.children.compactMap { $0 as? FolderTreeController }.first)
        let rt = try #require(rs.children.compactMap { $0 as? FolderTreeController }.first)
        #expect(lt.currentRoots(hasContainers: false).filter { $0.kind == .server }.map(\.title) == ["Left"])
        #expect(rt.currentRoots(hasContainers: false).filter { $0.kind == .server }.map(\.title) == ["Right"])
        // Keep the ownership assertions within synchronous delivery. Other suites may legitimately refresh all
        // sidebars for mounted volumes or Trash changes while an asynchronous connection is pending.
        left.remote.status.changed(a.id, connected: true)
        #expect(try items(ls).first?.tint == .systemGreen)
        #expect(try items(rs).first === rightItem)
        #expect(rightItem.tint == nil && right.remote.status.connected.isEmpty)
        var renamed = a; renamed.name = "Renamed"
        try left.remote.servers.save(renamed)
        #expect(left.remote.servers.all == [renamed])
        #expect(left.remote.servers.registry.server(id: a.id) == renamed)
        let saved = try #require(left.preferences.defaults.data(forKey: "remoteServers"))
        #expect(try JSONDecoder().decode([RemoteServer].self, from: saved) == [renamed])
        #expect(try items(ls).map(\.title) == ["Renamed"])
        #expect(try items(rs).first === rightItem)
        #expect(lt.currentRoots(hasContainers: false).filter { $0.kind == .server }.map(\.title) == ["Renamed"])
        ls.highlight(.folder(left.remote.copies.top(of: a.id)))
        let outline = try #require(views(ls.view, of: SidebarOutlineView.self).first { $0.dataSource === ls })
        #expect((outline.item(atRow: outline.selectedRow) as? SidebarItem)?.target == .server(a.id))
        left.remote.status.changed(a.id, connected: false)
        #expect(try items(ls).first?.tint == nil)
        #expect(try items(rs).first === rightItem)
        left.preferences.sidebarShowsTree = true
        let oldRoot = try #require(lt.currentRoots(hasContainers: false).first { $0.kind == .server })
        #expect(oldRoot.symbol == "externaldrive.connected.to.line.below")
        renamed.kind = .sftp
        try left.remote.servers.save(renamed)
        #expect(left.remote.servers.all == [renamed])
        #expect(left.remote.servers.registry.server(id: a.id) == renamed)
        let newRoot = try #require(lt.currentRoots(hasContainers: false).first { $0.kind == .server })
        #expect(newRoot !== oldRoot && newRoot.symbol == "server.rack")
        #expect(tree.snapshot() == before)
    }

    @Test func serviceOwnersAreReleasedAfterTheirSidebarAndConnectionsFinish() async throws {
        let tree = try TestTree("left/keep"), center = NotificationCenter()
        let server = server(name: "Fixture")
        var environment: Environment? = try Environment(tree, folder: "left", notifications: center, saved: [server])
        weak let remote = environment?.remote
        weak let store = remote?.servers
        weak let sessions = remote?.sessions
        weak let status = remote?.status
        weak let connections = remote?.connections
        weak var sidebar: SidebarViewController?
        try autoreleasepool {
            let native = SidebarViewController(services: try #require(environment?.services))
            sidebar = native
            _ = native.view
        }
        #expect(sidebar == nil)
        _ = try await remote?.sessions.backend(for: server.id)
        await remote?.sessions.disconnect(server.id)
        let before = tree.snapshot()
        environment = nil
        #expect(remote == nil)
        #expect(store == nil)
        #expect(sessions == nil)
        #expect(status == nil)
        #expect(connections == nil)
        #expect(tree.snapshot() == before)
    }

    @Test func browsingAndRemovalKeepMatchingIDsInSeparateEnvironments() async throws {
        let tree = try TestTree("left/keep", "right/keep"), center = NotificationCenter()
        let a = server(name: "Left"), b = server(a.id, name: "Right")
        let left = try Environment(tree, folder: "left", notifications: center, saved: [a])
        let right = try Environment(tree, folder: "right", notifications: center, saved: [b])
        defer { withExtendedLifetime((left, right)) {} }
        #expect(try await left.services.remoteBrowsing.open(a) == left.remote.copies.top(of: a.id))
        #expect(try await right.services.remoteBrowsing.open(b) == right.remote.copies.top(of: b.id))
        #expect(left.network.logins.withLock { $0.count == 1 && $0[0].0 == a && $0[0].1 == "left" })
        #expect(right.network.logins.withLock { $0.count == 1 && $0[0].0 == b && $0[0].1 == "right" })
        #expect(left.remote.status.connected == [a.id] && right.remote.status.connected == [b.id])
        let before = tree.snapshot()
        let removed = try #require(left.remote.remove(a))
        #expect(await removed.value)
        #expect(left.remote.servers.all.isEmpty && left.remote.status.connected.isEmpty)
        #expect(left.network.backend.closeCount == 1 && left.network.deletions.withLock { $0 } == [a.id])
        #expect(right.remote.servers.all == [b] && right.remote.status.connected == [b.id])
        #expect(right.network.backend.isAlive && right.network.deletions.withLock { $0.isEmpty })
        #expect(tree.snapshot() == before.filter { !$0.hasPrefix("left/cache/" + a.id + "/") })
        await right.remote.sessions.disconnect(b.id)
        #expect(tree.snapshot() == before.filter { !$0.hasPrefix("left/cache/" + a.id + "/") })
    }

    @Test func workspacePlansAndTooltipsUseTheirOwnServerPaths() async throws {
        let tree = try TestTree("left/keep", "right/keep"), center = NotificationCenter()
        let a = server(name: "Left"), b = server(a.id, name: "Right")
        let left = try Environment(tree, folder: "left", notifications: center, saved: [a])
        let right = try Environment(tree, folder: "right", notifications: center, saved: [b])
        defer { withExtendedLifetime((left, right)) {} }
        let before = tree.snapshot()
        let path = left.remote.copies.top(of: a.id).path
        let workspace = Workspace(name: "Work", tabs: [[path]], modes: [[BrowserViewMode.gallery.rawValue]])
        let plan = await left.services.workspaces.plan(workspace)
        #expect(plan.tabs.first?.first?.waiting == WaitingFolder(path: path, mode: BrowserViewMode.gallery.rawValue, server: a.id))
        #expect(plan.missing.isEmpty)
        #expect(await right.services.workspaces.plan(workspace).missing == [path])
        #expect(left.services.workspaces.help(workspace) == "Left")
        #expect(right.services.workspaces.help(workspace) == a.id)
        #expect(left.network.logins.withLock { $0.isEmpty } && right.network.logins.withLock { $0.isEmpty })
        #expect(tree.snapshot() == before)
    }

    private func connectAndDisconnect(_ form: ConnectToServerController, in environment: Environment,
                                      expectingSecret secret: String?) async throws -> RemoteServer {
        let connect = try #require(views(form.view, of: NSButton.self).first { $0.action == NSSelectorFromString("connect:") })
        try #require(connect.sendAction(connect.action, to: connect.target))
        await (try #require(form.connecting)).value
        let saved = try #require(environment.remote.servers.all.first)
        await environment.remote.sessions.disconnect(saved.id)
        let logins = environment.network.logins.withLock { $0 }
        #expect(logins.map(\.0) == [saved])
        #expect(logins.first?.1 == secret)
        return saved
    }

    @Test func theNativeSheetConnectsToTigrisWithTheExactAccessKeyID() async throws {
        _ = NSApplication.shared
        let tree = try TestTree("fixture/keep")
        let environment = try Environment(tree, folder: "fixture", notifications: NotificationCenter())
        let before = tree.snapshot()
        environment.services.connectionSettings.kind = .s3
        let form = environment.connectionSheet()
        let fields = views(form.view, of: NSTextField.self).filter { $0.isEditable && !$0.isHiddenOrHasHiddenAncestor }
        try #require(fields.count == 6)
        let region = fields[2], endpoint = fields[3], keyID = fields[4]
        let secret = try #require(fields.last as? NSSecureTextField)
        region.stringValue = "auto"
        endpoint.stringValue = "t3.storage.dev"
        keyID.stringValue = "tid_ExampleKey_123"
        secret.stringValue = "tsec_test_only"
        let saved = try await connectAndDisconnect(form, in: environment, expectingSecret: "tsec_test_only")
        #expect(saved.kind == .s3 && saved.host == "t3.storage.dev" && saved.region == "auto")
        #expect(saved.accessKeyID == "tid_ExampleKey_123")
        #expect(environment.network.backend.requests == ["/"])
        #expect(tree.snapshot() == before)
    }

    @Test(arguments: [ServerConnectionSettings.Kind.ftp, .sftp])
    func theNativeSheetSavesAndReopensTheSameLogin(_ kind: ServerConnectionSettings.Kind) async throws {
        _ = NSApplication.shared
        let tree = try TestTree("fixture/keep")
        let environment = try Environment(tree, folder: "fixture", notifications: NotificationCenter())
        defer { withExtendedLifetime(environment) {} }
        let before = tree.snapshot()
        environment.services.connectionSettings.kind = kind
        let form = environment.connectionSheet()
        let address = "user%40example.com@fixture.invalid"
        let field = try #require(views(form.view, of: NSComboBox.self).first)
        field.stringValue = address
        if kind == .ftp {
            let password = try #require(views(form.view, of: NSSecureTextField.self).first { !$0.isHiddenOrHasHiddenAncestor })
            password.stringValue = "typed password"
        }
        let saved = try await connectAndDisconnect(form, in: environment, expectingSecret: kind == .ftp ? "typed password" : nil)
        #expect(saved.user == "user@example.com" && saved.host == "fixture.invalid")
        let editing = environment.connectionSheet(editing: .server(saved))
        let canonical = (kind == .ftp ? "ftpes://" : "sftp://") + address
        #expect(views(editing.view, of: NSComboBox.self).first?.stringValue == canonical)
        let item = environment.remote.copies.top(of: saved.id).appending(path: "notes")
        let path = kind == .ftp ? canonical + "/notes" : "user@example.com@fixture.invalid:/notes"
        #expect(environment.remote.copies.displayPath(item) == path)
        #expect(tree.snapshot() == before)
    }

    @Test func theWindowsNativeServerSheetConnectsThroughItsOwnEnvironment() async throws {
        _ = NSApplication.shared
        let tree = try TestTree("left/keep", "right/keep"), center = NotificationCenter()
        let a = server(name: "Left"), b = server(a.id, name: "Right")
        let left = try Environment(tree, folder: "left", notifications: center, saved: [a])
        let right = try Environment(tree, folder: "right", notifications: center, saved: [b])
        let window = BrowserWindowController(location: tree.url("left"), services: left.services)
        defer { window.window?.close(); withExtendedLifetime((left, right)) {} }
        let sheet = window.serverController(editing: .server(a))
        var delivered: RemoteServer?
        sheet.onServer = { delivered = $0 }
        let before = tree.snapshot()
        let connect = try #require(views(sheet.view, of: NSButton.self).first { $0.action == NSSelectorFromString("connect:") })
        #expect(connect.sendAction(connect.action, to: connect.target))
        let request = try #require(sheet.connecting)
        await request.value
        #expect(delivered == a)
        #expect(left.network.logins.withLock { $0.count == 1 && $0[0].0 == a && $0[0].1 == "left" })
        #expect(right.network.logins.withLock { $0.isEmpty })
        #expect(left.remote.status.connected == [a.id] && right.remote.status.connected.isEmpty)
        #expect(left.remote.servers.all == [a] && right.remote.servers.all == [b])
        await left.remote.sessions.disconnect(a.id)
        #expect(tree.snapshot() == before)
    }

    @Test func disconnectNotificationsMoveOnlyTheirOwnersPanes() async throws {
        _ = NSApplication.shared
        let tree = try TestTree("left/keep", "right/keep"), center = NotificationCenter()
        let a = server(name: "Left"), b = server(a.id, name: "Right")
        let left = try Environment(tree, folder: "left", notifications: center, saved: [a])
        let right = try Environment(tree, folder: "right", notifications: center, saved: [b])
        let lp = try await left.services.remoteBrowsing.open(a), rp = try await right.services.remoteBrowsing.open(b)
        let lw = BrowserWindowController(location: lp, secondPane: lp, services: left.services)
        let rw = BrowserWindowController(location: rp, secondPane: rp, services: right.services)
        defer { lw.window?.close(); rw.window?.close(); withExtendedLifetime((left, right)) {} }
        let before = tree.snapshot(), otherLocations = rw.snapshot
        #expect(lw.snapshot.count == 2)
        #expect(lw.location.fileViewKey == lp.fileViewKey)
        #expect(left.remote.copies.server(containing: lw.location)?.server.id == a.id)
        let disconnect = try #require(left.remote.connections.disconnect(a))
        #expect(await disconnect.value)
        #expect(lw.waitingPanes.count == 2)
        #expect(lw.waitingPanes.allSatisfy { $0.folder.server == a.id })
        #expect(lw.location == Places.home)
        #expect(rw.snapshot == otherLocations && rw.waitingPanes.isEmpty)
        #expect(right.network.backend.isAlive)
        #expect(tree.snapshot() == before.filter { !$0.hasPrefix("left/cache/" + a.id + "/") })
        await right.remote.sessions.disconnect(b.id)
        #expect(tree.snapshot() == before.filter { !$0.hasPrefix("left/cache/" + a.id + "/") })
    }
}
