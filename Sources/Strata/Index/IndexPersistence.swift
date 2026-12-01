import Foundation
#if canImport(StrataModel)
import StrataModel
#endif

/// Stable identifiers in the on-disk block table.
nonisolated private enum IndexField: Int {
    case parent, firstChild, nextSibling, nameStart, nameLength, size, allocated, fileCount, mtime, fileKey, flags, names
}

/// The durable search index. Each committed revision owns its columns and replay checkpoint together.
nonisolated package enum IndexPersistence {
    package static let version: UInt32 = 9
    package static let cacheName = fileName(forVersion: version)
    package static let supersededCacheNames = supersededCacheNames(forVersion: version)
    /// Formats up to 6 were all saved as `index.sealed`, and each one since under its own number.
    private static let firstNumberedVersion: UInt32 = 7

    private static func fileName(forVersion version: UInt32) -> String { "index-v\(version).sealed" }

    /// The files no copy of Strata still in use reads once the format is `version`. The file of the format before
    /// it stays, so an older copy running beside the new one keeps its index; everything older goes.
    package static func supersededCacheNames(forVersion version: UInt32) -> [String] {
        let end = version > firstNumberedVersion ? version - 1 : firstNumberedVersion
        return ["index.sealed"] + (firstNumberedVersion..<end).map(fileName(forVersion:))
    }

    package struct Header {
        package var eventID: UInt64
        /// The journal `eventID` belongs to, one per root: empty when a root's volume had none.
        package var journal: [String]
        package var roots: [(id: Int32, path: String)]
        package var excluded: [String]
    }

    /// Remove the current format and its temporary and recovery files when indexing is disabled.
    package static func remove(_ file: URL) {
        SecureStorage.removeSuperseded(file)
        for suffix in IndexDatabase.recoverySuffixes { unlink(file.path + suffix) }
    }

    struct Commit { let revision: UUID; let columnBytes: Int }

    private struct Root: Codable, Equatable { let id: Int32; let path: String }

    private struct Checkpoint: Codable { let revision: UUID; let eventID: UInt64 }

    private struct Metadata: Codable, Equatable {
        var version = IndexPersistence.version
        let journal: [String]
        let roots: [Root]
        let excluded: [String]
        let entries: Int
        let nameBytes: Int

        func header(at eventID: UInt64) -> Header {
            Header(eventID: eventID, journal: journal, roots: roots.map { ($0.id, $0.path) }, excluded: excluded)
        }

        func validate(fileBytes: Int) throws {
            guard version == IndexPersistence.version, journal.count <= 10_000, roots.count <= 10_000,
                  journal.allSatisfy({ $0.utf8.count <= 1 << 20 }), roots.allSatisfy({ $0.path.utf8.count <= 1 << 20 }),
                  excluded.count <= 1_024, excluded.allSatisfy({ $0.utf8.count <= Int(PATH_MAX) }),
                  entries >= 0, entries <= Int32.max, nameBytes >= 0, nameBytes <= UInt32.max,
                  entries * 48 + nameBytes <= fileBytes else { throw IndexDatabase.Failure.invalidIndex }
        }
    }

    private enum Record: Int {
        case configuration = 1, checkpoint
    }

    private static func read<T: Decodable>(_ type: T.Type, _ record: Record, in database: IndexDatabase) throws -> T {
        try database.statement("SELECT data FROM metadata WHERE id = ?") { query in
            try query.integer(record.rawValue, at: 1)
            guard try query.next() else { throw IndexDatabase.Failure.invalidIndex }
            return try JSONDecoder().decode(type, from: Data(try query.bytes(at: 0)))
        }
    }

    private static func write<T: Encodable>(_ value: T, _ record: Record, in database: IndexDatabase) throws {
        let encoded = try JSONEncoder().encode(value)
        try database.statement("INSERT OR REPLACE INTO metadata VALUES(?, ?)") { statement in
            try statement.integer(record.rawValue, at: 1)
            try encoded.withUnsafeBytes { try statement.write(bytes: $0, at: 2) }
        }
    }

    /// The returned byte count is the actual column payload submitted to SQLite. Checkpoint-only
    /// transactions submit zero column bytes. SQLite journals and metadata have their own bounded overhead.
    @discardableResult
    package static func save(_ store: IndexStore, eventID: UInt64, journal: [String] = [], excluded: [String], to url: URL,
                             storage: SecureStorage.Context) throws -> Int {
        let key = try storage.databaseKey(for: url)
        return try store.persist { columns in
            let metadata = Metadata(journal: journal,
                                    roots: columns.roots.map { Root(id: $0.id, path: $0.path) }, excluded: excluded,
                                    entries: columns.count, nameBytes: columns.names.count)
            return try IndexDatabase.write(at: url, key: key, rebuilding: columns.databaseRevision == nil) { database, creating in
                try commit(columns, metadata: metadata, eventID: eventID, in: database, creating: creating)
            }
        }
    }

    private static func commit(_ columns: borrowing IndexStore.Storage, metadata: Metadata, eventID: UInt64,
                               in database: IndexDatabase, creating: Bool) throws -> Commit {
        try database.transaction(writing: true) {
            if creating {
                try database.execute("CREATE TABLE metadata(id INTEGER PRIMARY KEY, data BLOB NOT NULL)")
                try database.execute("CREATE TABLE blocks(col INTEGER, part INTEGER, data BLOB NOT NULL, PRIMARY KEY(col, part)) WITHOUT ROWID")
            }
            let needsSnapshot = creating || columns.databaseRevision == nil
            let previous = needsSnapshot ? nil : try read(Checkpoint.self, .checkpoint, in: database)
            let complete = needsSnapshot || columns.databaseRevision != previous?.revision
            // A concurrently saved cache may have different row IDs. Never apply our deltas to its columns.
            if complete && !creating { try database.execute("DELETE FROM blocks") }
            let submitted = try database.statement("INSERT OR REPLACE INTO blocks VALUES(?, ?, ?)") { statement in
                try columns.writeBlocks(all: complete) { column, part, bytes in
                    try statement.integer(column, at: 1)
                    try statement.integer(part, at: 2)
                    try statement.write(bytes: bytes, at: 3)
                }
            }
            let previousConfiguration = complete ? nil : try read(Metadata.self, .configuration, in: database)
            let configurationChanged = metadata != previousConfiguration
            if !complete, submitted == 0, !configurationChanged, let previous, previous.eventID == eventID {
                return Commit(revision: previous.revision, columnBytes: 0)
            }
            if configurationChanged { try write(metadata, .configuration, in: database) }
            let checkpoint = Checkpoint(revision: UUID(), eventID: eventID)
            try write(checkpoint, .checkpoint, in: database)
            return Commit(revision: checkpoint.revision, columnBytes: submitted)
        }
    }

    static func loadForStartup(from url: URL, storage: SecureStorage.Context, importingPreviousIndex: Bool) throws -> (IndexStore, Header) {
        SecureStorage.sweepStaleTemporaries(of: url)
        var info = stat()
        if importingPreviousIndex, url.lastPathComponent == cacheName, lstat(url.path, &info) < 0, errno == ENOENT {
            let previous = url.deletingLastPathComponent().appending(path: fileName(forVersion: 8))
            return try LegacyIndexSnapshot.load(from: previous, storage: storage)
        }
        return try load(from: url, storage: storage)
    }

    package static func load(from url: URL, storage: SecureStorage.Context) throws -> (IndexStore, Header) {
        let database = try IndexDatabase(file: url, key: storage.databaseKey(for: url))
        return try database.transaction(writing: false) {
            let metadata = try read(Metadata.self, .configuration, in: database)
            let checkpoint = try read(Checkpoint.self, .checkpoint, in: database)
            let header = metadata.header(at: checkpoint.eventID)
            let fileBytes = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            try metadata.validate(fileBytes: fileBytes)
            let store = IndexStore()
            try store.write { columns in
                try database.statement("SELECT col, part, data FROM blocks ORDER BY col, part") { blocks in
                    var reader = try BlockReader(blocks)
                    columns.parent = try reader.load(.parent, count: metadata.entries)
                    columns.firstChild = try reader.load(.firstChild, count: metadata.entries)
                    columns.nextSibling = try reader.load(.nextSibling, count: metadata.entries)
                    columns.nameStart = try reader.load(.nameStart, count: metadata.entries)
                    columns.nameLength = try reader.load(.nameLength, count: metadata.entries)
                    columns.size = try reader.load(.size, count: metadata.entries)
                    columns.allocated = try reader.load(.allocated, count: metadata.entries)
                    columns.fileCount = try reader.load(.fileCount, count: metadata.entries)
                    columns.mtime = try reader.load(.mtime, count: metadata.entries)
                    columns.fileKey = try reader.load(.fileKey, count: metadata.entries)
                    columns.flags = try reader.load(.flags, count: metadata.entries)
                    columns.names = try reader.load(.names, count: metadata.nameBytes)
                    guard reader.finished else { throw IndexDatabase.Failure.invalidIndex }
                }
                columns.roots = header.roots
                guard validStructure(columns) else { throw IndexDatabase.Failure.invalidIndex }
                columns.recountDeletedEntries()
                columns.databaseRevision = checkpoint.revision
                columns.clearCommittedBlocks()
            }
            return (store, header)
        }
    }

    private struct BlockReader {
        let blocks: IndexDatabase.Statement
        private var hasRow: Bool
        var finished: Bool { !hasRow }

        init(_ blocks: IndexDatabase.Statement) throws {
            self.blocks = blocks
            hasRow = try blocks.next()
        }

        mutating func load<T>(_ column: IndexField, count: Int) throws -> IndexColumn<T> {
            let headroom = count < 4096 ? 0 : min(max(1024, count / 8), (16 * 1024 * 1024) / MemoryLayout<T>.stride)
            let values = try ContiguousArray<T>(unsafeUninitializedCapacity: count + headroom) { buffer, initialized in
                let capacity = IndexColumn<T>.blockCapacity
                while initialized < count {
                    let elements = min(capacity, count - initialized)
                    guard hasRow, try blocks.integer(at: 0) == column.rawValue, try blocks.integer(at: 1) == initialized / capacity
                    else { throw IndexDatabase.Failure.invalidIndex }
                    let bytes = try blocks.bytes(at: 2)
                    guard bytes.count == elements * MemoryLayout<T>.stride, let source = bytes.baseAddress,
                          let base = buffer.baseAddress else { throw IndexDatabase.Failure.invalidIndex }
                    UnsafeMutableRawPointer(base + initialized).copyMemory(from: source, byteCount: bytes.count)
                    initialized += elements
                    hasRow = try blocks.next()
                }
            }
            return IndexColumn(values)
        }
    }

    /// Authentication protects bytes, not the invariants of an index saved by an earlier build.
    /// Check offsets and links before search can dereference them or walk an ancestor chain.
    static func validStructure(_ store: borrowing IndexStore.Storage) -> Bool {
        let count = store.count
        guard count <= Int32.max else { return false }
        func validLink(_ id: Int32) -> Bool { id == -1 || (id >= 0 && Int(id) < count) }
        var roots = Set<Int32>()
        for root in store.roots {
            guard root.id >= 0, Int(root.id) < count, roots.insert(root.id).inserted,
                  store.parent[Int(root.id)] == -1,
                  store.flags[Int(root.id)] & IndexStore.Flag.directory != 0 else { return false }
        }
        for i in 0..<count {
            let parent = store.parent[i]
            guard (parent == -1 && roots.contains(Int32(i))) || (parent >= 0 && Int(parent) < i),
                  validLink(store.firstChild[i]), validLink(store.nextSibling[i]),
                  Int(store.nameStart[i]) + Int(store.nameLength[i]) <= store.names.count,
                  store.size[i] >= 0, store.allocated[i] >= 0 else { return false }
            if parent >= 0, store.flags[Int(parent)] & IndexStore.Flag.directory == 0 { return false }
        }
        var linked = [Bool](repeating: false, count: count)
        for i in 0..<count where store.flags[i] & IndexStore.Flag.deleted == 0 {
            var child = store.firstChild[i]
            var names = Set<ContiguousArray<UInt8>>()
            while child >= 0 {
                let id = Int(child)
                guard !linked[id], store.flags[id] & IndexStore.Flag.deleted == 0, store.parent[id] == Int32(i) else { return false }
                let start = Int(store.nameStart[id]), length = Int(store.nameLength[id])
                guard names.insert(ContiguousArray(store.names[start..<(start + length)])).inserted else { return false }
                linked[id] = true
                child = store.nextSibling[id]
            }
        }
        return (0..<count).allSatisfy {
            store.parent[$0] == -1 || linked[$0] || store.flags[$0] & IndexStore.Flag.deleted != 0
        }
    }
}

nonisolated extension IndexStore.Storage {
    fileprivate func writeBlocks(all: Bool, _ write: (Int, Int, UnsafeRawBufferPointer) throws -> Void) throws -> Int {
        var submitted = 0
        func column<T>(_ field: IndexField, _ values: IndexColumn<T>) throws {
            try values.writeBlocks(all: all) { part, bytes in
                try write(field.rawValue, part, bytes)
                submitted += bytes.count
            }
        }
        try column(.parent, parent)
        try column(.firstChild, firstChild)
        try column(.nextSibling, nextSibling)
        try column(.nameStart, nameStart)
        try column(.nameLength, nameLength)
        try column(.size, size)
        try column(.allocated, allocated)
        try column(.fileCount, fileCount)
        try column(.mtime, mtime)
        try column(.fileKey, fileKey)
        try column(.flags, flags)
        try column(.names, names)
        return submitted
    }

    mutating func clearCommittedBlocks() {
        parent.didCommit()
        firstChild.didCommit()
        nextSibling.didCommit()
        nameStart.didCommit()
        nameLength.didCommit()
        size.didCommit()
        allocated.didCommit()
        fileCount.didCommit()
        mtime.didCommit()
        fileKey.didCommit()
        flags.didCommit()
        names.didCommit()
    }
}
