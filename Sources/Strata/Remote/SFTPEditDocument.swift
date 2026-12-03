import CryptoKit
import Foundation

/// A draft lives outside the disposable server cache and remains available if an editor, connection or Strata quits.
package nonisolated struct SFTPEditDocument: Sendable {
    package let server: RemoteServer
    package let draft: URL
    private let draftIdentity: FileIdentity
    private let workIdentity: FileIdentity
    private let sessionIdentity: FileIdentity
    package let remotePath: String
    package let revision: Revision

    package struct Revision: Equatable, Sendable {
        let digest: Data
        let size: UInt64?
        let permissions: UInt32?
        let owner: UInt32?
        let group: UInt32?
        let modified: UInt32?

        init(digest: Data, attributes: SFTPAttributes) {
            self.digest = digest
            size = attributes.size
            permissions = attributes.permissions
            owner = attributes.uid
            group = attributes.gid
            modified = attributes.modificationTime
        }
    }

    package enum Save: Equatable, Sendable {
        case unchanged
        case published(Revision, previous: String)
    }

    static func checkout(server: RemoteServer, path: String, storage: SecureStorage.Context, client: SFTPClient, stop: StopFlag) throws -> Self {
        guard !stop.isSet else { throw CancellationError() }
        let name = RemotePath.name(path)
        guard path.hasPrefix("/"), ContainerCopies.isSafeName(name), try client.lstat(path).isRegularFile else { throw POSIXError(.EINVAL) }
        let canonical = RemotePath.join(try client.realPath(RemotePath.parent(path)), name)
        guard try client.realPath(path) == canonical else { throw POSIXError(.ESTALE) }
        let root = storage.url("Remote Edits", isDirectory: true)
        let parent = try ChosenFile.openDirectory(root.path)
        defer { close(parent) }
        let id = UUID().uuidString
        guard mkdirat(parent, id, 0o700) == 0 else { throw POSIXError(.EIO) }
        let dir = openat(parent, id, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dir >= 0 else { throw POSIXError(.EIO) }
        var keepDraft = false
        defer {
            if !keepDraft { ChosenFile.removeCreatedEntry(dir, named: id, in: parent) }
            close(dir)
        }
        guard mkdirat(dir, "Work", 0o700) == 0 else { throw POSIXError(.EIO) }
        let work = openat(dir, "Work", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard work >= 0 else { throw POSIXError(.EIO) }
        defer {
            if !keepDraft { ChosenFile.removeCreatedEntry(work, named: "Work", in: dir) }
            close(work)
        }
        let fd = openat(work, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer {
            if !keepDraft { ChosenFile.removeCreatedEntry(fd, named: name, in: work) }
            try? file.close()
        }
        let revision = try version(canonical, client: client, stop: stop) { try file.write(contentsOf: $0) }
        try file.synchronize()
        let draft = root.appending(path: id, directoryHint: .isDirectory).appending(path: "Work", directoryHint: .isDirectory).appending(path: name)
        guard !stop.isSet else { throw CancellationError() }
        var fileInfo = stat(), workInfo = stat(), sessionInfo = stat()
        guard fstat(fd, &fileInfo) == 0, fstat(work, &workInfo) == 0, fstat(dir, &sessionInfo) == 0 else { throw POSIXError(.EIO) }
        let document = Self(server: server, draft: draft, draftIdentity: .from(fileInfo), workIdentity: .from(workInfo),
                            sessionIdentity: .from(sessionInfo), remotePath: canonical, revision: revision)
        try document.verifyFolders()
        guard try ChosenFile(draft, resolveParent: false).identity == document.draftIdentity else { throw POSIXError(.ESTALE) }
        keepDraft = true
        return document
    }

    /// Checkout finished after the originating pane closed. Only discard the untouched draft before launch.
    @concurrent package func discardUnopened() async {
        guard (try? verifyFolders()) != nil, let chosen = try? ChosenFile(draft, resolveParent: false),
              chosen.identity == draftIdentity else { return }
        try? chosen.withParent { parent, name, _ in _ = unlinkat(parent, name, 0) }
        let work = draft.deletingLastPathComponent()
        for (folder, identity) in [(work, workIdentity), (work.deletingLastPathComponent(), sessionIdentity)] {
            guard let empty = try? ChosenFile(folder, resolveParent: false), empty.identity == identity else { return }
            try? empty.withParent { parent, name, _ in _ = unlinkat(parent, name, AT_REMOVEDIR) }
        }
    }

    private func verifyFolders() throws {
        let work = draft.deletingLastPathComponent()
        guard try ChosenFile(work, resolveParent: false).identity == workIdentity,
              try ChosenFile(work.deletingLastPathComponent(), resolveParent: false).identity == sessionIdentity
        else { throw POSIXError(.ESTALE) }
    }

    private static func version(_ path: String, client: SFTPClient, stop: StopFlag,
                                consume: (Data) throws -> Void = { _ in }) throws -> Revision {
        var hash = SHA256()
        let attributes = try client.inspectFile(path, stop: { stop.isSet }) { bytes in
            hash.update(data: bytes)
            try consume(bytes)
        }
        return Revision(digest: Data(hash.finalize()), attributes: attributes)
    }

    private static var conflict: RemoteError {
        .refused(String(localized: "The server file changed. Your draft is on this Mac."))
    }

    /// The local reader pins the file through staging, including editor saves made by replacing its inode.
    func publish(expected: Revision, client: SFTPClient, stop: StopFlag) throws -> Save {
        try verifyFolders()
        let source = try FileReadSource(draft, resolveParent: false)
        let file = try source.open()
        defer { try? file.close() }
        var hash = SHA256()
        while let chunk = try FileRead.chunk(file, upToCount: 128 << 10), !chunk.isEmpty {
            guard !stop.isSet else { throw CancellationError() }
            hash.update(data: chunk)
        }
        let digest = Data(hash.finalize())
        try source.verify(file)
        if digest == expected.digest { return .unchanged }
        guard try Self.version(remotePath, client: client, stop: stop) == expected else { throw Self.conflict }
        guard let mode = expected.permissions, mode & 0o7000 == 0 else { throw POSIXError(.EPERM) }
        try file.seek(toOffset: 0)
        let transaction = SFTPEditTransaction(original: remotePath, client: client)
        try verifyFolders()
        try transaction.recordRecovery(in: draft.deletingLastPathComponent().deletingLastPathComponent(), server: server)
        return try transaction.publish(stage: {
            try client.upload(file, to: transaction.staged, permissions: mode & 0o777, exclusive: true, progress: { _ in }, stop: { stop.isSet })
            try source.verify(file)
            let staged = try Self.version(transaction.staged, client: client, stop: stop)
            guard staged.digest == digest, staged.permissions == mode, staged.owner == expected.owner, staged.group == expected.group
            else { throw POSIXError(.ESTALE) }
            try verifyFolders()
            return staged
        }, checkClaim: {
            guard try Self.version(transaction.previous, client: client, stop: stop) == expected else { throw Self.conflict }
            guard !stop.isSet else { throw CancellationError() }
        })
    }
}

/// A normal SFTP rename refuses an occupied destination. Verify the exact item displaced before installing the edit.
/// Keeping that inode under a recovery name also preserves writes through handles opened before the rename.
nonisolated struct SFTPEditTransaction {
    let original: String
    let client: SFTPClient
    private let directory: String
    private let id = UUID().uuidString
    var staged: String { RemotePath.join(directory, "edited") }
    var previous: String { RemotePath.join(directory, "original") }

    init(original: String, client: SFTPClient) {
        self.original = original
        self.client = client
        directory = RemotePath.join(RemotePath.parent(original), ".strata-edit-" + id)
    }

    func prepare() throws {
        try client.makeFolder(directory, permissions: 0o700)
        let attributes = try client.lstat(directory)
        guard attributes.isDirectory, let mode = attributes.permissions, mode & 0o077 == 0,
              try client.realPath(directory) == directory else { throw POSIXError(.EPERM) }
    }

    /// Record the paths before the first rename. Even an app crash or a lost SFTP reply leaves the user a receipt.
    func recordRecovery(in folder: URL, server: RemoteServer) throws {
        let data = try JSONSerialization.data(withJSONObject: ["server": server.address, "file": original,
            "previousVersion": previous, "stagedEdit": staged], options: [.prettyPrinted, .sortedKeys])
        let dir = try ChosenFile.openDirectory(folder.path)
        defer { close(dir) }
        let fd = openat(dir, "save-" + id + ".json", O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        try file.write(contentsOf: data)
        try file.synchronize()
        guard fsync(dir) == 0 else { throw POSIXError(.EIO) }
    }

    func install(checkClaim: () throws -> Void) throws {
        // A lost reply can mean the server already moved the file. Preserve both recovery names in that case.
        do { try client.rename(original, to: previous) }
        catch { throw SFTPEditRecovery(previous: previous, staged: staged, cause: error) }
        do {
            try checkClaim()
            try client.rename(staged, to: original)
        } catch {
            let cause = error
            do { try client.rename(previous, to: original) }
            catch { throw SFTPEditRecovery(previous: previous, staged: staged, cause: cause) }
            throw cause
        }
    }

    func publish(stage: () throws -> SFTPEditDocument.Revision, checkClaim: () throws -> Void) throws -> SFTPEditDocument.Save {
        try prepare()
        do {
            let revision = try stage()
            try install(checkClaim: checkClaim)
            return .published(revision, previous: previous)
        } catch let recovery as SFTPEditRecovery {
            throw recovery
        } catch {
            // SFTP v3 cannot unlink by handle. An occupied staging name or a lost reply gives us no ownership of that name.
            throw SFTPEditRecovery(previous: previous, staged: staged, cause: error)
        }
    }
}

/// Lost replies make the outcome uncertain even when the server performed the rename.
nonisolated struct SFTPEditRecovery: LocalizedError {
    let previous: String
    let staged: String
    let cause: Error
    var errorDescription: String? { cause.localizedDescription }
    var recoverySuggestion: String? {
        String(localized: "Before retrying, check the original file and these recovery paths: \(previous) and \(staged).")
    }
}
