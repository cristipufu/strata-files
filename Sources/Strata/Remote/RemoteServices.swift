import Foundation

/// A window's saved servers, sessions and cached files share one owner. Native windows use the application's
/// existing services; independent environments keep the same server IDs in separate registries and copy roots.
package final class RemoteServices {
    package static let shared = RemoteServices(servers: .shared, status: .shared, sessions: .shared,
                                       files: .shared, connections: .shared, notifications: .default,
                                       preferences: .shared, mounter: .live)

    package let servers: RemoteServerStore
    package let shares: NetworkShareStore
    package let mounter: ServerMounter
    package let status: RemoteStatus
    package let sessions: RemoteSessions
    package let files: RemoteFiles
    package let connections: RemoteConnections
    package let notifications: NotificationCenter
    package var copies: RemoteCopyStore { files.copies }
    package var uploadSelection: RemoteUploadSelection {
        RemoteUploadSelection(names: copies.nameSnapshot, servers: servers.registry.snapshot)
    }
    package var browsing: RemoteBrowsing { RemoteBrowsing(sessions: sessions, files: files) }

    private init(servers: RemoteServerStore, status: RemoteStatus, sessions: RemoteSessions, files: RemoteFiles,
                 connections: RemoteConnections, notifications: NotificationCenter, preferences: Prefs, mounter: ServerMounter) {
        self.servers = servers
        self.shares = NetworkShareStore(preferences: preferences, notifications: notifications)
        self.mounter = mounter
        self.status = status
        self.sessions = sessions
        self.files = files
        self.connections = connections
        self.notifications = notifications
    }

    package convenience init(preferences: Prefs, credentials: RemoteKeychain, copyRoot: URL,
                     connector: RemoteConnector, notifications: NotificationCenter = NotificationCenter(),
                     mounter: ServerMounter = .unavailable) {
        let registry = RemoteServerRegistry()
        let servers = RemoteServerStore(preferences: preferences, credentials: credentials, registry: registry,
                                        notifications: notifications)
        servers.load()
        let status = RemoteStatus(notifications: notifications)
        let sessions = RemoteSessions(server: { registry.server(id: $0) }, connect: { server in
            try await connector.connect(server, server.usesKeychain ? credentials.secret(for: server) : nil)
        }, changed: { await status.changed($0, connected: $1) })
        let copies = RemoteCopyStore(root: copyRoot, server: { registry.server(id: $0) })
        let files = RemoteFiles(sessions: sessions, copies: copies)
        let connections = RemoteConnections(catalog: RemoteConnectionCatalog(store: servers), sessions: sessions,
            connector: connector, discard: { await files.discard($0) }, disconnected: { id in
                notifications.post(name: .remoteServerDisconnected, object: servers, userInfo: ["serverID": id])
            })
        self.init(servers: servers, status: status, sessions: sessions, files: files, connections: connections,
                  notifications: notifications, preferences: preferences, mounter: mounter)
    }

    /// Keep the confirmed definition and its owner through cleanup and saved-setting callbacks.
    @discardableResult
    package func remove(_ server: RemoteServer) -> Task<Bool, Never>? {
        connections.remove(server) { servers.forget(server) }
    }

    package func open(_ share: SavedShare, mountedAt candidate: URL?) async throws -> URL {
        guard shares.all.contains(share) else { throw CancellationError() }
        let result = await mounter.open(share.address.url, reusing: candidate.map(ServerMounter.ExistingMount.verify))
        try Task.checkCancellation()
        guard shares.all.contains(share), let result else { throw CancellationError() }
        switch result {
        case .success(let mounted): return mounted.folder
        case .failure(let problem): throw RemoteError.refused(problem.message)
        }
    }
}
