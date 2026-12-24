import Foundation

/// A server environment's copy locations and server lookup travel together. Paths from another environment never
/// resolve here, even when both environments use the same saved server ID.
package nonisolated struct RemoteCopyStore: Sendable {
    package let root: URL
    private let rootPath: String
    private let lookup: @Sendable (String) -> RemoteServer?
    let spellings = RemoteSpellings()

    package static let shared = RemoteCopyStore(
        root: SecureStorage.Context.shared.caches.appending(path: "Servers.noindex", directoryHint: .isDirectory),
        server: { RemoteRegistry.shared.server(id: $0) })

    package init(root: URL, server: @escaping @Sendable (String) -> RemoteServer?) {
        self.root = root.lexicallyStandardized
        rootPath = self.root.path
        lookup = server
    }

    package func contains(_ url: URL) -> Bool { url.isFileURL && contains(path: PathSpelling.short(url)) }

    func contains(path: String) -> Bool {
        FilePathKey(rootPath).contains(FilePathKey(path))
    }

    package func server(containing url: URL) -> (server: RemoteServer, top: URL)? {
        guard url.isFileURL, let id = FilePathKey(url).firstComponent(under: FilePathKey(rootPath)),
              RemoteServer.isValidID(id), let server = lookup(id), server.id == id else { return nil }
        return (server, top(of: id))
    }

    package func account(at url: URL) -> RemoteServer? {
        guard let (server, top) = server(containing: url), server.browsesBuckets,
              url.lexicallyStandardized.path == top.path else { return nil }
        return server
    }

    package func top(of id: String) -> URL { root.appending(path: id, directoryHint: .isDirectory) }

    /// A server's copy, made if needed (0700, like the rest of Strata's caches).
    package func prepare(_ server: RemoteServer) throws -> URL {
        try withServerDirectory(server) { _ in }
        return top(of: server.id)
    }

    /// The account and bucket directories are opened relative to their parents without following links.
    /// Only visiting a bucket creates its cache directory.
    func prepareBucket(_ name: String, on server: RemoteServer) throws -> URL {
        guard server.browsesBuckets, server.kind.acceptsBucket(name) else { throw RemoteError.unknownServer }
        try withServerDirectory(server, subfolders: [name]) { _ in }
        return top(of: server.id).appending(path: name, directoryHint: .isDirectory)
    }

    /// A directly opened folder may have no cached parents. Create only the path the server just listed,
    /// and bind the writer to the directory we reached without following a replacement link.
    func prepareListing(_ path: String, on server: RemoteServer) throws -> FileIdentity {
        let parts = PathSpelling.normalizedComponents(path)
        guard parts.allSatisfy(CopyWriter.acceptsName) else { throw CocoaError(.fileReadInvalidFileName) }
        return try withServerDirectory(server, subfolders: parts) { directory in
            var info = stat()
            guard fstat(directory, &info) == 0 else { throw CocoaError(.fileReadUnknown) }
            return FileIdentity.from(info)
        }
    }

    private func withServerDirectory<T>(_ server: RemoteServer, subfolders: [String] = [], perform: (Int32) throws -> T) throws -> T {
        guard RemoteServer.isValidID(server.id) else { throw RemoteError.unknownServer }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let parent = open(rootPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parent >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { close(parent) }
        var directory = try Self.openDirectory(server.id, in: parent)
        defer { close(directory) }
        for part in subfolders {
            let next = try Self.openDirectory(part, in: directory)
            close(directory)
            directory = next
        }
        return try perform(directory)
    }

    private static func openDirectory(_ name: String, in parent: Int32) throws -> Int32 {
        guard mkdirat(parent, name, 0o700) == 0 || errno == EEXIST else { throw CocoaError(.fileWriteUnknown) }
        let child = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard child >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        // On a case-insensitive disk openat can return a differently spelled sibling. Check the opened descriptor
        // without enumerating every cached bucket on the normal path.
        var bytes = [UInt8](repeating: 0, count: Int(MAXPATHLEN))
        let found = bytes.withUnsafeMutableBytes { buffer in
            guard let start = buffer.baseAddress else { return false }
            return fcntl(child, F_GETPATH, start) == 0
        }
        let exactName = found ? bytes.prefix(while: { $0 != 0 }).split(separator: UInt8(ascii: "/")).last?.elementsEqual(name.utf8) == true
                              : Archiver.hasEntry(name, in: parent)
        guard exactName else { close(child); throw CocoaError(.fileWriteNoPermission) }
        return child
    }

    package var nameSnapshot: RemoteNameSnapshot { spellings.snapshot }

    package func serverPath(of url: URL, top: URL) -> String? {
        nameSnapshot.path(of: url, top: top)
    }

    package func matches(_ url: URL, path: String, top: URL) -> Bool {
        nameSnapshot.matches(url, path: path, top: top)
    }

    package func displayPath(_ url: URL) -> String? {
        guard let (server, top) = server(containing: url), let path = serverPath(of: url, top: top) else { return nil }
        switch server.kind {
        case .ftp:
            var endpoint = server
            endpoint.path = path
            return endpoint.address
        case .webdav:
            // The share's own path: Strata's "/" is the address's folder.
            var endpoint = server
            let top = server.path ?? "/"
            endpoint.path = path == "/" ? top : (top == "/" ? path : top + path)
            return endpoint.address
        case .sftp: return "\(server.user.map { $0 + "@" } ?? "")\(server.host):\(path)"
        case .azure, .googleStorage:
            guard path != "/" else { return server.address }
            let separator = server.browsesBuckets ? "" : "/"
            return server.address + separator + S3Signer.encode(String(path.unicodeScalars.dropFirst()), keepSlash: true)
        case .s3:
            if server.browsesBuckets { return path == "/" ? server.address : "s3://" + String(path.unicodeScalars.dropFirst()) }
            return "s3://\(server.bucket ?? "")\(path == "/" ? "" : path)"
        }
    }

    package func isPlaceholder(_ url: URL) -> Bool {
        guard contains(url) else { return false }
        var info = stat()
        return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG && ContainerCopies.isPlaceholderMode(info.st_mode)
    }

    /// One server's copy, gone (disconnecting, removing the server).
    package func remove(_ id: String) {
        guard RemoteServer.isValidID(id) else { return }
        spellings.forget(under: top(of: id))
        let parent = open(rootPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parent >= 0 else { return }
        defer { close(parent) }
        Archiver.removeTree(id, in: parent)
    }

    /// Moves every copy aside (instantly) for `removeSetAside` to delete: at quit, and at launch for what a crash left.
    package func setAsideForRemoval() {
        spellings.removeAll()
        guard FileManager.default.fileExists(atPath: rootPath) else { return }
        let aside = root.deletingLastPathComponent().appending(path: "Servers-removed-\(UUID().uuidString).noindex")
        try? FileManager.default.moveItem(at: root, to: aside)
    }

    /// Removes what was set aside (beside the copies' folder).
    package func removeSetAside() {
        let parent = root.deletingLastPathComponent()
        for name in (try? FileManager.default.contentsOfDirectory(atPath: parent.path)) ?? [] where name.hasPrefix("Servers-removed-") {
            Archiver.removeTree(parent.appending(path: name))
        }
    }
}
