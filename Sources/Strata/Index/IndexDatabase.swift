import Foundation
import SQLCipher
import StrataModel

/// Short-lived connections keep the cache replaceable when the index is rebuilt or switched off.
/// SQLite owns locking, rollback after interruption, and the atomic commit of blocks with their checkpoint.
nonisolated final class IndexDatabase {
    enum Failure: Error {
        case unsafeFile, invalidIndex, sqlite(Int32, String)
    }

    private static let maximumValueBytes: Int32 = 32 * 1024 * 1024
    static let recoverySuffixes = ["-journal", "-wal", "-shm"]
    private let handle: OpaquePointer

    init(file: URL, key: Data) throws {
        // Existing stores and rollback journals are never opened through links or special files.
        for suffix in [""] + Self.recoverySuffixes {
            var info = stat()
            if lstat(file.path + suffix, &info) == 0 {
                guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_uid == geteuid() else {
                    throw Failure.unsafeFile
                }
            } else if errno != ENOENT || suffix.isEmpty { throw Failure.unsafeFile }
        }
        var database: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW | SQLITE_OPEN_PRIVATECACHE | SQLITE_OPEN_NOMUTEX
        let result = sqlite3_open_v2(file.path, &database, flags, nil)
        guard result == SQLITE_OK, let database else {
            sqlite3_close(database)
            throw Failure.sqlite(result, "opening index")
        }
        handle = database
        let rawKey = "x'" + key.map { String(format: "%02x", $0) }.joined() + "'"
        try check(sqlite3_key(handle, rawKey, Int32(rawKey.utf8.count)))
        try check(sqlite3_busy_timeout(handle, 1000))
        sqlite3_limit(handle, SQLITE_LIMIT_LENGTH, Self.maximumValueBytes)
        try execute("PRAGMA trusted_schema = OFF")
        try execute("PRAGMA temp_store = MEMORY")
        try execute("PRAGMA synchronous = FULL")
    }

    deinit { sqlite3_close(handle) }

    /// The length of the same file the read transaction holds. A reused Foundation URL can cache a
    /// size from before a commit, and the pathname can be replaced while this database is open.
    func fileSize() throws -> Int {
        var file: UnsafeMutablePointer<sqlite3_file>?
        try check(sqlite3_file_control(handle, "main", SQLITE_FCNTL_FILE_POINTER, &file))
        guard let file, let getSize = file.pointee.pMethods?.pointee.xFileSize else { throw Failure.invalidIndex }
        var bytes: sqlite3_int64 = 0
        try check(getSize(file, &bytes))
        guard let length = Int(exactly: bytes), length >= 0 else { throw Failure.invalidIndex }
        return length
    }

    func transaction<T>(writing: Bool, _ work: () throws -> T) throws -> T {
        try execute(writing ? "BEGIN IMMEDIATE" : "BEGIN")
        do {
            let value = try work()
            try execute("COMMIT")
            return value
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    func execute(_ sql: String) throws {
        try check(sqlite3_exec(handle, sql, nil, nil, nil))
    }

    private func check(_ result: Int32) throws {
        guard result == SQLITE_OK else { throw Failure.sqlite(result, String(cString: sqlite3_errmsg(handle))) }
    }

    func statement<T>(_ sql: String, _ body: (Statement) throws -> T) throws -> T {
        var prepared: OpaquePointer?
        try check(sqlite3_prepare_v2(handle, sql, -1, &prepared, nil))
        guard let prepared else { throw Failure.invalidIndex }
        defer { sqlite3_finalize(prepared) }
        return try body(Statement(database: self, handle: prepared))
    }

    struct Statement {
        fileprivate let database: IndexDatabase
        fileprivate let handle: OpaquePointer

        func integer(_ value: Int, at index: Int32) throws {
            try database.check(sqlite3_bind_int64(handle, index, Int64(value)))
        }

        func write(bytes: UnsafeRawBufferPointer, at index: Int32) throws {
            // The borrowed bytes cover this step only. Reset and release the binding before returning.
            guard let count = Int32(exactly: bytes.count), count <= maximumValueBytes else { throw Failure.invalidIndex }
            try database.check(sqlite3_bind_blob(handle, index, bytes.baseAddress, count, nil))
            defer {
                sqlite3_reset(handle)
                sqlite3_clear_bindings(handle)
            }
            guard try !next() else { throw Failure.invalidIndex }
        }

        func next() throws -> Bool {
            switch sqlite3_step(handle) {
            case SQLITE_ROW: return true
            case SQLITE_DONE: return false
            case let result: try database.check(result); return false
            }
        }

        func integer(at index: Int32) throws -> Int {
            guard sqlite3_column_type(handle, index) == SQLITE_INTEGER else { throw Failure.invalidIndex }
            return Int(sqlite3_column_int64(handle, index))
        }

        func bytes(at index: Int32) throws -> UnsafeRawBufferPointer {
            guard sqlite3_column_type(handle, index) == SQLITE_BLOB else { throw Failure.invalidIndex }
            let count = Int(sqlite3_column_bytes(handle, index))
            guard let base = sqlite3_column_blob(handle, index), count > 0 else { throw Failure.invalidIndex }
            return UnsafeRawBufferPointer(start: base, count: count)
        }
    }

    /// Rebuild a readable database under SQLite's writer lock as another process may still have it
    /// open. Only a fresh snapshot may replace an unreadable format. Busy and I/O errors propagate.
    static func write<T>(at url: URL, key: Data, rebuilding: Bool,
                         _ work: (IndexDatabase, _ creating: Bool) throws -> T) throws -> T {
        var info = stat()
        let exists = lstat(url.path, &info) == 0
        guard exists || errno == ENOENT else { throw Failure.unsafeFile }
        if exists, !rebuilding || info.st_mode & S_IFMT != S_IFLNK {
            do {
                return try work(IndexDatabase(file: url, key: key), false)
            } catch Failure.sqlite(let code, _) where rebuilding && [SQLITE_NOTADB, SQLITE_CORRUPT, SQLITE_ERROR].contains(code) {
                // A completed rebuild can replace a cache whose database or schema is unreadable.
            }
        }
        let expected = exists ? FileIdentity.from(info) : nil
        return try replace(at: url, key: key, replacing: expected) { try work($0, true) }
    }

    /// Build new databases privately. A failed build never replaces the last usable cache or follows
    /// a symlink at the destination. Subsequent commits update the published database in place.
    static func replace<T>(at url: URL, key: Data, replacing expected: FileIdentity?, build: (IndexDatabase) throws -> T) throws -> T {
        let temporary = url.path + "." + UUID().uuidString + ".tmp"
        let fd = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        close(fd)
        defer { unlink(temporary) }
        let result: T
        do {
            let database = try IndexDatabase(file: URL(fileURLWithPath: temporary), key: key)
            // A crash discards this unpublished file. It needs no recovery file of its own.
            try database.execute("PRAGMA journal_mode = MEMORY")
            // Return pages freed by a rebuilt or compacted index to the filesystem at commit.
            try database.execute("PRAGMA auto_vacuum = FULL")
            result = try build(database)
        }
        // A live writer or interrupted SQLite transaction must finish on its own database.
        for suffix in recoverySuffixes {
            var info = stat()
            guard lstat(url.path + suffix, &info) < 0, errno == ENOENT else { throw Failure.unsafeFile }
        }
        guard FileIdentity.read(url.path) == expected else { throw Failure.unsafeFile }
        let flags = expected == nil ? UInt32(RENAME_EXCL) : 0
        guard renamex_np(temporary, url.path, flags) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return result
    }
}
