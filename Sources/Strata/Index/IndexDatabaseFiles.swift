import Foundation
import StrataModel
import StrataSupport

/// SQLite locks protect database transactions. A lock on the private containing directory also covers
/// times when the database has no inode, including first publication and removal of the recovery files.
nonisolated final class IndexDatabaseFiles {
    enum Access { case shared, exclusive }
    enum Format { case plain, sealedSnapshot, database }
    private static let lockRetryInterval: TimeInterval = 0.05
    private static let staleTemporaryAge: TimeInterval = 600
    private let directory: Int32
    let url: URL

    static func withAccess<T>(to url: URL, _ access: Access, checkCancellation: () throws -> Void = {},
                              _ work: (IndexDatabaseFiles) throws -> T) throws -> T {
        let files = try IndexDatabaseFiles(url, access: access, checkCancellation: checkCancellation)
        return try withExtendedLifetime(files) { try work(files) }
    }

    private init(_ url: URL, access: Access, checkCancellation: () throws -> Void) throws {
        self.url = url
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC
        let fd = open(url.deletingLastPathComponent().path, flags)
        guard fd >= 0 else { throw Self.posixError() }
        directory = fd
        let operation = (access == .exclusive ? LOCK_EX : LOCK_SH) | LOCK_NB
        while flock(fd, operation) < 0 {
            guard errno == EWOULDBLOCK || errno == EINTR else { throw Self.posixError() }
            // Only a contended cache waits. Retirement can interrupt a load even if another copy is suspended.
            try checkCancellation()
            Thread.sleep(forTimeInterval: Self.lockRetryInterval)
        }
    }

    deinit { close(directory) }

    private static func posixError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

    func status(of name: String) throws -> stat? {
        var info = stat()
        if fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 { return info }
        guard errno == ENOENT else { throw Self.posixError() }
        return nil
    }

    func identity(of name: String) throws -> FileIdentity? {
        try status(of: name).map(FileIdentity.from)
    }

    private func unlinkIfPresent(_ name: String) throws {
        if unlinkat(directory, name, 0) < 0, errno != ENOENT { throw Self.posixError() }
    }

    func remove(format: Format, named sibling: String? = nil) throws {
        let name = sibling ?? url.lastPathComponent
        guard !name.isEmpty, name != ".", name != "..", !name.utf8.contains(0), !name.utf8.contains(UInt8(ascii: "/")) else {
            throw IndexDatabase.Failure.unsafeFile
        }
        try unlinkIfPresent(name)
        if format == .database {
            for suffix in IndexDatabase.recoverySuffixes { try unlinkIfPresent(name + suffix) }
        }
        try unlinkIfPresent(name + ".tmp")
        if format != .plain { try sweepStaleTemporaries(of: name) }
    }

    func sweepStaleTemporaries(of name: String? = nil) throws {
        let prefix = (name ?? url.lastPathComponent) + "."
        let cutoff = Date.now.timeIntervalSince1970 - Self.staleTemporaryAge
        for name in DirectoryEntryName.names(inFolder: directory) where name.hasPrefix(prefix) && name.hasSuffix(".tmp") {
            guard UUID(uuidString: String(name.dropFirst(prefix.count).dropLast(4))) != nil else { continue }
            var info = stat()
            guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  Double(info.st_mtimespec.tv_sec) < cutoff else { continue }
            try unlinkIfPresent(name)
        }
    }

    /// Only a fresh index can replace an unreadable format. Busy and I/O errors leave its contents alone.
    func write<T>(key: Data, rebuilding: Bool, _ work: (IndexDatabase, _ creating: Bool) throws -> T) throws -> T {
        let name = url.lastPathComponent
        var info = stat()
        let exists = fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0
        guard exists || errno == ENOENT else { throw Self.posixError() }
        let replacingLink = rebuilding && info.st_mode & S_IFMT == S_IFLNK
        if exists && !replacingLink {
            do {
                return try work(IndexDatabase(file: url, key: key), false)
            } catch let error as IndexDatabase.Failure where rebuilding && error.unreadableDatabase {
                // A completed rebuild can replace a cache whose database or schema is unreadable.
            }
        }
        return try replace(key: key, replacing: exists ? FileIdentity.from(info) : nil) { try work($0, true) }
    }

    func replace<T>(key: Data, replacing expected: FileIdentity?, build: (IndexDatabase) throws -> T) throws -> T {
        let name = url.lastPathComponent
        let temporary = name + "." + UUID().uuidString + ".tmp"
        let fd = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Self.posixError() }
        var info = stat()
        let identified = fstat(fd, &info) == 0
        close(fd)
        guard identified else { throw IndexDatabase.Failure.unsafeFile }
        let owned = FileIdentity.from(info)
        defer { if (try? identity(of: temporary)) == owned { try? unlinkIfPresent(temporary) } }
        let result: T
        do {
            let database = try IndexDatabase(file: url.deletingLastPathComponent().appending(path: temporary), key: key)
            // An interrupted private build can be discarded. Published connections use a disk rollback journal.
            try database.execute("PRAGMA journal_mode = MEMORY")
            try database.execute("PRAGMA auto_vacuum = FULL")
            result = try build(database)
        }
        for suffix in IndexDatabase.recoverySuffixes {
            guard try identity(of: name + suffix) == nil else { throw IndexDatabase.Failure.unsafeFile }
        }
        guard try identity(of: temporary) == owned, try identity(of: name) == expected else { throw IndexDatabase.Failure.unsafeFile }
        let flags = expected == nil ? UInt32(RENAME_EXCL) : 0
        guard renameatx_np(directory, temporary, directory, name, flags) == 0 else { throw Self.posixError() }
        return result
    }
}
