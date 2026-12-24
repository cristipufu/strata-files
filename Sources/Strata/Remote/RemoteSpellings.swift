import Foundation
import Synchronization

/// Take both snapshots before asking about replacements. A server can be edited in another window
/// while the sheet is open, and an upload can read from more than one server.
package nonisolated struct RemoteUploadSelection: Sendable {
    package let names: RemoteNameSnapshot
    let servers: [String: RemoteServer]

    package init(names: RemoteNameSnapshot, servers: [String: RemoteServer]) {
        self.names = names
        self.servers = servers
    }
}

/// Capture the mapping when the command is issued, even if a large selection will be resolved
/// later on the server actor. The dictionary shares storage until a listing changes it.
package nonisolated struct RemoteNameSnapshot: Sendable {
    fileprivate let folders: [String: [String: String]]

    package func path(of url: URL, top: URL) -> String? {
        guard let path = RemoteCopies.remotePath(of: url, top: top) else { return nil }
        return resolve(path, under: top)
    }

    func matches(_ url: URL, path: String, top: URL) -> Bool {
        self.path(of: url, top: top)?.utf8.elementsEqual(path.utf8) == true
    }

    func resolve(_ path: String, under top: URL, composeUnknown: Bool = false) -> String {
        // A server name can decompose entirely to ASCII in a file URL, including Greek punctuation.
        guard !folders.isEmpty || composeUnknown else { return path }
        var local = top.path
        return PathSpelling.normalizedComponents(path).reduce("/") { parent, part in
            let name = folders[local]?[part] ?? (composeUnknown ? part.precomposedStringWithCanonicalMapping : part)
            local += "/" + name
            return RemotePath.join(parent, name)
        }
    }
}

/// A file URL can decompose an accent at any level. Keep the server's bytes for the non-ASCII names
/// represented in this copy. Lookups from menus and the Inspector never have to open a directory.
nonisolated final class RemoteSpellings: Sendable {
    private typealias Names = [String: String]
    private let folders = Mutex<[String: Names]>([:])

    var snapshot: RemoteNameSnapshot { folders.withLock { RemoteNameSnapshot(folders: $0) } }

    func record(_ listing: CopyWriter.Applied, at path: String, under top: URL) {
        var names: Names = [:]
        for entry in listing.visible where Self.needsSpelling(entry.name) { names[entry.name] = entry.name }
        let parts = PathSpelling.normalizedComponents(path)
        var local = top.path
        folders.withLock { folders in
            // A starting folder can be opened without ever listing its parents.
            for part in parts {
                if Self.needsSpelling(part) { folders[local, default: [:]][part] = part }
                local += "/" + part
            }
            folders[local] = names.isEmpty ? nil : names
            guard !listing.removedFolders.isEmpty else { return }
            let parent = FilePathKey(local)
            for key in folders.keys {
                guard let first = FilePathKey(key).firstComponent(under: parent) else { continue }
                if listing.removedFolders.contains(first) { folders[key] = nil }
            }
        }
    }

    func forget(under top: URL) {
        let root = FilePathKey(top)
        folders.withLock { folders in
            for key in folders.keys where root.contains(FilePathKey(key)) { folders[key] = nil }
        }
    }

    func removeAll() { folders.withLock { $0.removeAll() } }

    private static func needsSpelling(_ name: String) -> Bool { name.utf8.contains { $0 >= 0x80 } }
}
