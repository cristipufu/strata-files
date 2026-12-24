import Foundation
import StrataFiles

extension UUID {
    /// Foundation accepts a valid UUID followed by a null byte and more text. Bind only the complete identifier.
    package nonisolated init?(actionIdentifier text: some StringProtocol) {
        guard text.utf8.count == 36 else { return nil }
        self.init(uuidString: String(text))
    }
}

extension KeyedDecodingContainer {
    nonisolated func actionIdentifier(forKey key: Key) throws -> UUID {
        guard let id = try UUID(actionIdentifier: decode(String.self, forKey: key)) else { throw ActionError.storage }
        return id
    }
}

/// A nil revision means no catalog has ever been saved. Even an empty saved list has its own revision.
nonisolated package struct ActionCatalog: Codable, Equatable, Sendable {
    private static let currentVersion = 1
    package static let empty = Self(version: currentVersion, revision: nil, actions: [])

    private let version: Int
    package let revision: UUID?
    package let actions: [CustomAction]

    private init(version: Int, revision: UUID?, actions: [CustomAction]) {
        self.version = version
        self.revision = revision
        self.actions = actions
    }

    package init(actions: [CustomAction]) throws {
        self.init(version: Self.currentVersion, revision: UUID(), actions: actions)
        try validate()
    }

    package init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        version = try fields.decode(Int.self, forKey: .version)
        guard version == Self.currentVersion else { throw ActionError.storage }
        revision = try fields.actionIdentifier(forKey: .revision)
        var records = try fields.nestedUnkeyedContainer(forKey: .actions)
        var decoded: [CustomAction] = []
        while !records.isAtEnd {
            guard decoded.count < CustomAction.maximumActions else { throw ActionError.storage }
            decoded.append(try records.decode(CustomAction.self))
        }
        actions = decoded
    }

    func validate() throws {
        guard version == Self.currentVersion, revision != nil, actions.count <= CustomAction.maximumActions,
              Set(actions.map(\.id)).count == actions.count else { throw ActionError.storage }
        for action in actions {
            guard CustomAction.validName(action.name, excluding: action.id, among: actions) else { throw ActionError.name }
            guard action.symbol.utf8.count <= 64, action.scope != .files || !action.onBackground else { throw ActionError.storage }
            if !action.extensions.isEmpty {
                guard action.scope != .folders,
                      try CustomAction.extensions(from: action.extensions.joined(separator: ",")) == action.extensions else {
                    throw ActionError.extensions
                }
            }
            switch action.target {
            case .tool(let tool):
                guard CustomAction.validPath(tool.path), CustomAction.validPath(tool.resolvedPath),
                      tool.digest.count == 32 else { throw ActionError.tool }
            case .shortcut(let shortcut):
                guard CustomAction.validShortcutName(shortcut.name) else { throw ActionError.shortcut }
            }
        }
    }
}

/// A process-local actor serializes requests. A directory lock also protects the revision check and atomic
/// replacement across two running copies. An unreadable or unfamiliar catalog must never become an empty save.
package actor ActionRepository {
    package static let filename = "custom-actions.sealed"
    private static let maximumLength = 1 << 20
    private let storage: SecureStorage.Context

    package init(storage: SecureStorage.Context) {
        self.storage = storage
    }

    package func load() throws -> ActionCatalog {
        try locked(LOCK_SH) { try read($0) }
    }

    package func save(_ actions: [CustomAction], replacing revision: UUID?) throws -> ActionCatalog {
        let next = try ActionCatalog(actions: actions)
        return try locked(LOCK_EX) { url in
            guard try read(url).revision == revision else { throw ActionError.storage }
            let data = try JSONEncoder().encode(next)
            guard data.count <= Self.maximumLength / 2 else { throw ActionError.storage }
            try Task.checkCancellation()
            try storage.write(data, to: url)
            return next
        }
    }

    private func locked(_ mode: Int32, perform: (URL) throws -> ActionCatalog) throws -> ActionCatalog {
        do {
            try Task.checkCancellation()
            let directory = try ChosenFile.openDirectory(storage.directory.path)
            defer { close(directory) }
            guard flock(directory, mode | LOCK_NB) == 0 else { throw ActionError.storage }
            return try perform(storage.url(Self.filename))
        } catch {
            try Task.checkCancellation()
            throw ActionError.storage
        }
    }

    private func read(_ url: URL) throws -> ActionCatalog {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            guard errno == ENOENT else { throw ActionError.storage }
            return .empty
        }
        guard info.st_mode & S_IFMT == S_IFREG else { throw ActionError.storage }
        let reader = try SecureStorage.Reader(url: url, storage: storage)
        guard reader.maximumLength <= Self.maximumLength else { throw ActionError.storage }
        let catalog = try JSONDecoder().decode(ActionCatalog.self, from: reader.readToEnd())
        try catalog.validate()
        return catalog
    }
}
