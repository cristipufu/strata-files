import Darwin
import Foundation
import StrataModel
import StrataSupport

private nonisolated func ioError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

nonisolated final class MigrationFolder {
    private static let maximumRecordCount = 1 << 20
    fileprivate let fd: Int32

    init(_ url: URL) throws { fd = try ChosenFile.openDirectory(url.path) }
    private init(fd: Int32) { self.fd = fd }
    deinit { close(fd) }

    static func existing(_ url: URL) throws -> MigrationFolder? {
        do { return try MigrationFolder(url) }
        catch POSIXError.ENOENT { return nil }
        catch POSIXError.ENOTDIR { return nil }
        catch POSIXError.ELOOP { return nil }
    }

    func lock() throws {
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw ioError() }
    }

    func unlock() { flock(fd, LOCK_UN) }

    func checkStorageFolders(at url: URL, children names: [String]) throws {
        var root = stat()
        guard fstat(fd, &root) == 0, root.st_uid == geteuid(), root.st_mode & 0o077 == 0 else {
            throw POSIXError(.EACCES)
        }
        guard try ChosenFile(url, resolveParent: false).identity == FileIdentity.from(root) else {
            throw POSIXError(.ESTALE)
        }
        for name in names {
            if let child = try info(name), child.st_mode & S_IFMT == S_IFLNK { throw POSIXError(.ELOOP) }
        }
    }

    func records() throws -> [UUID] {
        var records: [UUID] = []
        try ChosenFile.forEachName(in: fd) { name in
            guard let id = UUID(uuidString: name), name == id.uuidString else { return }
            guard records.count < Self.maximumRecordCount else { throw POSIXError(.EOVERFLOW) }
            records.append(id)
        }
        return records
    }

    func names(endingIn suffix: String, limit: Int) throws -> [String] {
        var names: [String] = []
        try ChosenFile.forEachName(in: fd, limit: limit) { name in
            if name.hasSuffix(suffix) { names.append(name) }
        }
        return names.sorted()
    }

    private func info(_ name: String) throws -> stat? {
        var info = stat()
        if fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 { return info }
        guard errno == ENOENT else { throw ioError() }
        return nil
    }

    func contains(_ name: String) throws -> Bool { try info(name) != nil }

    func folder(_ name: String) throws -> MigrationFolder? {
        guard try contains(name) else { return nil }
        let child = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard child >= 0 else { throw ioError() }
        return MigrationFolder(fd: child)
    }

    func makeFolder(_ name: String) throws -> MigrationFolder {
        if mkdirat(fd, name, 0o700) != 0, errno != EEXIST { throw ioError() }
        guard let child = try folder(name) else { throw POSIXError(.ESTALE) }
        return child
    }

    func file(_ name: String, limit: Int) throws -> MigrationFile? {
        guard let named = try info(name), named.st_mode & S_IFMT == S_IFREG, named.st_uid == geteuid() else { return nil }
        guard !DatalessFile.isDataless(named) else { throw POSIXError(.EAGAIN) }
        let source = openat(fd, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard source >= 0 else { throw ioError() }
        let handle = FileHandle(fileDescriptor: source, closeOnDealloc: true)
        var opened = stat()
        guard fstat(source, &opened) == 0, opened.st_mode & S_IFMT == S_IFREG,
              FileIdentity.from(opened) == FileIdentity.from(named) else { throw POSIXError(.ESTALE) }
        guard (0...limit).contains(Int(opened.st_size)) else { return nil }
        guard !DatalessFile.isDataless(opened) else { throw POSIXError(.EAGAIN) }
        return MigrationFile(handle: handle, folder: self, name: name, identity: FileIdentity.from(opened))
    }

    fileprivate func holds(_ name: String, _ identity: FileIdentity) throws -> Bool {
        try info(name).map(FileIdentity.from) == identity
    }

    func publish(_ data: Data, named name: String) throws {
        let temporary = "." + UUID().uuidString + ".tmp"
        let output = openat(fd, temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard output >= 0 else { throw ioError() }
        let file = FileHandle(fileDescriptor: output, closeOnDealloc: true)
        defer {
            ChosenFile.removeCreatedEntry(output, named: temporary, in: fd)
            try? file.close()
        }
        try file.write(contentsOf: data)
        try file.synchronize()
        var opened = stat()
        guard fstat(output, &opened) == 0, try holds(temporary, .from(opened)) else { throw POSIXError(.ESTALE) }
        guard renameatx_np(fd, temporary, fd, name, UInt32(RENAME_EXCL)) == 0, fsync(fd) == 0 else { throw ioError() }
    }
}

nonisolated struct MigrationFile {
    let handle: FileHandle
    fileprivate let folder: MigrationFolder
    fileprivate let name: String
    fileprivate let identity: FileIdentity

    func lock() throws {
        guard flock(handle.fileDescriptor, LOCK_EX | LOCK_NB) == 0 else { throw ioError() }
        guard try folder.holds(name, identity) else { throw POSIXError(.ESTALE) }
    }

    /// The ticket or recovery receipt becomes visible last. A retry between the two steps may
    /// reuse the very same companion, never a look-alike that was already in the destination.
    func withCompanion(in target: MigrationFolder, publish: () throws -> Void) throws {
        guard try folder.holds(name, identity) else { throw POSIXError(.ESTALE) }
        if linkat(folder.fd, name, target.fd, name, 0) != 0, errno != EEXIST { throw ioError() }
        guard try target.holds(name, identity) else { throw POSIXError(.EEXIST) }
        guard fsync(target.fd) == 0 else { throw ioError() }
        try publish()
        if try target.holds(name, identity) {
            ChosenFile.removeCreatedEntry(handle.fileDescriptor, named: name, in: folder.fd)
        }
    }

    func move(to target: MigrationFolder) throws {
        guard try folder.holds(name, identity) else { throw POSIXError(.ESTALE) }
        guard renameatx_np(folder.fd, name, target.fd, name, UInt32(RENAME_EXCL)) == 0 else { throw ioError() }
        guard fsync(target.fd) == 0, fsync(folder.fd) == 0 else { throw ioError() }
    }
}
