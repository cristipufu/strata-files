import Foundation

/// A grouping moves siblings on one volume. Capture the parent once and the items themselves, including
/// links, before creating anything. A large selection needs no open descriptor per item.
package nonisolated struct SiblingSelection: Sendable {
    struct Item: Sendable {
        let url: URL
        let identity: FileIdentity
        var name: String { url.lastPathComponent }
    }

    let parent: URL
    let parentIdentity: FileIdentity
    let items: [Item]
    package typealias DidMove = @Sendable (URL) -> Void
    let didMove: DidMove?

    /// Safe for menu validation. In an expanded list a selected ancestor takes its descendants with it.
    /// A disk may supply no stable file number, for example for an empty file on ExFAT. Its synthetic
    /// inode changes on a move, so neither kind of Undo could subsequently identify it.
    package static func siblings(in entries: [FileEntry]) -> [URL]? {
        guard entries.allSatisfy({ $0.fileNumber != nil }) else { return nil }
        let urls = entries.map(\.url)
        let outermost = FileOps.outermost(urls)
        guard let first = outermost.first else { return nil }
        let parent = FilePathKey(first.deletingLastPathComponent())
        guard outermost.allSatisfy({ FilePathKey($0.deletingLastPathComponent()) == parent }) else { return nil }
        return outermost
    }

    @concurrent package static func prepare(_ entries: [FileEntry], copies: CopyProviders,
                                           didMove: DidMove? = nil) async throws -> Self {
        try Task.checkCancellation()
        guard let siblings = siblings(in: entries), let first = siblings.first else { throw POSIXError(.EINVAL) }
        var listed: [FilePathKey: FileEntry] = [:]
        for entry in entries {
            try Task.checkCancellation()
            guard !entry.isVolume else { throw FileOps.HoldsADisk() }
            try validate(entry.url, copies: copies)
            listed[FilePathKey(entry.locationKey)] = entry
        }
        let parent = first.deletingLastPathComponent()
        try validate(parent, copies: copies)
        let fd = try ChosenFile.openDirectory(parent.path)
        defer { close(fd) }
        let identity = try FileIdentity.read(in: fd, named: ".")
        guard faccessat(fd, ".", W_OK | X_OK, 0) == 0 else { throw CocoaError(.fileWriteNoPermission) }
        var names = Set<String>()
        let items = try siblings.map { url in
            try Task.checkCancellation()
            let name = url.lastPathComponent
            // History keys are strings. Two distinct on-disk spellings must never share an ownership record.
            guard names.insert(name).inserted else { throw POSIXError(.EINVAL) }
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw posixError() }
            let found = FileIdentity.from(info)
            guard let entry = listed[FilePathKey(url)], entry.isSymlink == (info.st_mode & S_IFMT == S_IFLNK),
                  found.matchesListing(number: entry.fileNumber, created: entry.created) else { throw POSIXError(.ESTALE) }
            guard info.st_dev == identity.device, info.st_mode & S_IFMT != S_IFDIR || !FileOps.isWholeDisk(url) else {
                throw FileOps.HoldsADisk()
            }
            guard info.st_flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE | UF_APPEND | SF_APPEND) == 0 else {
                throw CocoaError(.fileWriteNoPermission, userInfo: [NSFilePathErrorKey: url.path])
            }
            return Item(url: url, identity: found)
        }
        return Self(parent: parent, parentIdentity: identity, items: items, didMove: didMove)
    }

    static func validate(_ url: URL, copies: CopyProviders) throws {
        guard url.isFileURL, !url.path.utf8.contains(0), !["", "/", ".", ".."].contains(url.lastPathComponent),
              PathSpelling.short(url.path).utf8.elementsEqual(PathSpelling.short(url).utf8) else { throw POSIXError(.EINVAL) }
        guard !ReadOnlyCopies.contains(url, copies: copies) else { throw FileOps.insideArchiveError }
        guard !Trash.isTrash(url), !Trash.isInTrash(url) else { throw CocoaError(.fileWriteNoPermission) }
    }

    func withParent<T>(_ body: (Int32) throws -> T) throws -> T {
        let fd = try ChosenFile.openDirectory(parent.path)
        defer { close(fd) }
        guard try FileIdentity.read(in: fd, named: ".") == parentIdentity else { throw POSIXError(.ESTALE) }
        return try body(fd)
    }

    func excluding(_ moved: Self) -> Self {
        let names = Set(moved.items.map(\.name))
        return Self(parent: parent, parentIdentity: parentIdentity,
                    items: items.filter { !names.contains($0.name) }, didMove: didMove)
    }

    func checkItems(in source: Int32) throws {
        for item in items {
            try Task.checkCancellation()
            guard try FileIdentity.read(in: source, named: item.name) == item.identity else { throw POSIXError(.ESTALE) }
        }
    }

    /// One member might need its old name back from the enclosing folder itself. Anything else in
    /// the way, even a dangling link, blocks the entire operation before its first move.
    func checkDestinations(in directory: Int32, allowing container: FileIdentity? = nil) throws -> Bool {
        var occupiedByContainer = false
        for item in items {
            try Task.checkCancellation()
            do {
                guard try FileIdentity.read(in: directory, named: item.name) == container else {
                    throw FileOps.nameTaken(item.name, at: item.url)
                }
                occupiedByContainer = true
            } catch POSIXError.ENOENT { continue }
        }
        return occupiedByContainer
    }

    /// The two open directories stay fixed through the batch and rollback. Never displace a file that arrived
    /// at either end. If rollback itself is blocked, the caller journals only what actually stayed moved.
    func move(from source: Int32, to destination: Int32, into folder: URL,
              finish: () throws -> Void) throws -> (moved: Self, failure: Error?) {
        var done: [Item] = []
        do {
            for item in items {
                try Task.checkCancellation()
                let target = folder.appending(path: item.name)
                do { try Self.move(item, from: source, to: destination) }
                catch POSIXError.EEXIST { throw FileOps.nameTaken(item.name, at: target) }
                done.append(item)
                didMove?(target)
            }
            try Task.checkCancellation()
            try finish()
            return (self, nil)
        } catch {
            let remaining = done.reversed().filter { item in
                do { try Self.move(item, from: destination, to: source); return false }
                catch { return true }
            }
            guard !remaining.isEmpty else { throw error }
            return (Self(parent: parent, parentIdentity: parentIdentity, items: remaining.reversed(), didMove: didMove), error)
        }
    }

    private static func move(_ item: Item, from source: Int32, to destination: Int32) throws {
        try ExclusiveRename.move(item.name, in: source, to: item.name, in: destination, expected: item.identity)
    }

    static func posixError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}
