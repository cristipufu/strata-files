import Foundation
import Synchronization

extension Notification.Name {
    /// A server was saved, edited or removed.
    package static let remoteServersChanged = Notification.Name("StrataRemoteServersChanged")
    /// A server's files were let go (`object`: its saved-server store, `serverID`: its ID).
    package static let remoteServerDisconnected = Notification.Name("StrataRemoteServerDisconnected")
}

/// The servers you've connected to, in their saved order. Credentials stay in the owning keychain, never preferences.
/// Independent environments own their store, registry and credentials together.
package final class RemoteServerStore {
    package static let shared = RemoteServerStore(preferences: .shared, credentials: .shared,
                                                  registry: RemoteRegistry.shared, notifications: .default)

    private let preferences: Prefs
    package let credentials: RemoteKeychain
    package let registry: RemoteServerRegistry
    private let notifications: NotificationCenter
    private let key = "remoteServers"

    package init(preferences: Prefs, credentials: RemoteKeychain, registry: RemoteServerRegistry,
         notifications: NotificationCenter) {
        self.preferences = preferences
        self.credentials = credentials
        self.registry = registry
        self.notifications = notifications
    }

    package var all: [RemoteServer] {
        guard let data = preferences.defaults.data(forKey: key),
              let saved = try? JSONDecoder().decode([RemoteServer].self, from: data) else { return [] }
        return saved.filter { $0.validate() == nil && RemoteServer.isValidID($0.id) }
    }

    package func server(id: String) -> RemoteServer? { all.first { $0.id == id } }

    package func save(_ server: RemoteServer, secret: String? = nil) throws {
        guard RemoteServer.isValidID(server.id) else { throw RemoteError.unknownServer }
        if let problem = server.validate() { throw RemoteError.refused(problem.message) }
        if server.usesKeychain, let secret, !credentials.setSecret(secret, for: server) {
            throw RemoteError.refused(String(localized: "The secret key couldn’t be saved in your keychain."))
        }
        let previous = all
        var saved = previous.filter { $0.id != server.id }
        if let index = previous.firstIndex(where: { $0.id == server.id }) {
            saved.insert(server, at: min(index, saved.count))
        } else {
            saved.append(server)
        }
        persist(saved)
    }

    /// No suspension or work after notification: an observer may immediately save this ID with a new secret.
    @discardableResult
    package func forget(_ server: RemoteServer) -> Bool {
        guard self.server(id: server.id) == server else { return false }
        guard credentials.delete(server) else { return false }
        persist(all.filter { $0.id != server.id })
        return true
    }

    package func load() { registry.update(all) }

    private func persist(_ servers: [RemoteServer]) {
        preferences.defaults.set(try? JSONEncoder().encode(servers), forKey: key)
        registry.update(servers)
        notifications.post(name: .remoteServersChanged, object: self)
    }
}

/// Mapping cached paths happens off the main thread; each environment publishes its own immutable definitions here.
package nonisolated final class RemoteServerRegistry: Sendable {
    private let servers = Mutex<[String: RemoteServer]>([:])

    package func update(_ list: [RemoteServer]) {
        servers.withLock { $0 = Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a }) }
    }

    package func server(id: String) -> RemoteServer? { servers.withLock { $0[id] } }
    var snapshot: [String: RemoteServer] { servers.withLock { $0 } }
}

package nonisolated enum RemoteRegistry {
    package static let shared = RemoteServerRegistry()
}
