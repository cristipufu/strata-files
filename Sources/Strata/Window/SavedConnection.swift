import Foundation

/// One list for the manager and its editor. Mounts and providers keep their own storage,
/// connection lifetimes and file operations, even when their identifiers happen to match.
enum SavedConnection: Equatable, Identifiable {
    case server(RemoteServer)
    case share(SavedShare)

    enum ID: Hashable {
        case server(String)
        case share(UUID)
    }

    var id: ID {
        switch self {
        case .server(let server): .server(server.id)
        case .share(let share): .share(share.id)
        }
    }

    var name: String {
        switch self {
        case .server(let server): server.name
        case .share(let share): share.name
        }
    }

    var kind: ServerConnectionSettings.Kind {
        guard case .server(let server) = self else { return .share }
        return switch server.kind {
        case .s3: .s3
        case .sftp: .sftp
        case .ftp: .ftp
        case .webdav: .webdav
        case .azure: .azure
        case .googleStorage: .googleStorage
        }
    }

    var address: String {
        switch self {
        case .server(let server): server.address
        case .share(let share): share.address.string
        }
    }

    var server: RemoteServer? {
        if case .server(let server) = self { return server }
        return nil
    }

    var share: SavedShare? {
        if case .share(let share) = self { return share }
        return nil
    }

    func isCurrent(in remote: RemoteServices) -> Bool {
        switch self {
        case .server(let server): remote.servers.server(id: server.id) == server
        case .share(let share): remote.shares.all.contains(share)
        }
    }
}
