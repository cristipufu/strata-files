import Foundation
import os
#if canImport(StrataModel)
import StrataModel
#endif

/// Stable identifiers in the on-disk block table.
nonisolated private enum IndexField: Int {
    case parent = 0, firstChild = 1, nextSibling = 2, nameStart = 3, nameLength = 4, size = 5
    case allocated = 6, fileCount = 7, mtime = 8, fileKey = 9, flags = 10, names = 11
}

/// The durable search index. Each committed revision owns its columns and replay checkpoint together.
nonisolated package enum IndexPersistence {
    package static let version: UInt32 = 10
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
        package var repair: IndexRepair? = nil
        /// The journal `eventID` belongs to, one per root: empty when a root's volume had none.
        package var journal: [String]
        package var roots: [(id: Int32, path: String)]
        package var excluded: [String]
    }

    /// The unnumbered format and versions 7 and 8 were sealed streams. Only database formats have SQLite sidecars.
    private static let snapshotNames = Set(["index.sealed", fileName(forVersion: 7), fileName(forVersion: 8)])

    package static func removeSuperseded(in storage: SecureStorage.Context, preservingImport: Bool = false) {
        remove(storage.url("index.bin"), format: .plain)
        // A direct v8 upgrade can still import its sealed snapshot until the first database exists.
        var info = stat()
        let awaitingDatabase = preservingImport && [cacheName, fileName(forVersion: 9)].allSatisfy {
            lstat(storage.url($0).path, &info) < 0 && errno == ENOENT
        }
        for name in supersededCacheNames {
            if awaitingDatabase && name == fileName(forVersion: 8) { continue }
            remove(storage.url(name), format: snapshotNames.contains(name) ? .sealedSnapshot : .database)
        }
    }

    /// Remove the current format and its temporary and recovery files when indexing is disabled.
    package static func remove(_ file: URL) {
        remove(file, format: .database)
    }

    private static func remove(_ file: URL, format: IndexDatabaseFiles.Format) {
        do {
            try IndexDatabaseFiles.withAccess(to: file, .exclusive) { try $0.remove(format: format) }
        } catch let error as POSIXError where error.code == .ENOENT {
            // The private directory is already gone.
        } catch {
            Logger(subsystem: "dev.strata.app", category: "index").error("Could not remove saved index: \(error)")
        }
    }

    private struct Root: Codable, Equatable { let id: Int32; let path: String }

    private struct Checkpoint: Codable {
        let revision: UUID
        let eventID: UInt64
        let repair: IndexRepair?
    }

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

        func validate(fileBytes: Int, expectedVersion: UInt32) throws {
            guard version == expectedVersion, journal.count <= 10_000, roots.count <= 10_000,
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
        let query = try database.prepare("SELECT data FROM metadata WHERE id = ?")
        try query.integer(record.rawValue, at: 1)
        guard try query.next() else { throw IndexDatabase.Failure.invalidIndex }
        return try JSONDecoder().decode(type, from: query.data(at: 0))
    }

    private static func write<T: Encodable>(_ value: T, _ record: Record, in database: IndexDatabase) throws {
        let statement = try database.prepare("INSERT OR REPLACE INTO metadata VALUES(?, ?)")
        let encoded = try JSONEncoder().encode(value)
        try statement.integer(record.rawValue, at: 1)
        try encoded.withUnsafeBytes { try statement.write(bytes: $0, at: 2) }
    }

    /// The returned byte count is the actual column payload submitted to SQLite. Checkpoint-only
    /// transactions submit zero column bytes. SQLite journals and metadata have their own bounded overhead.
    @discardableResult
    package static func save(_ store: IndexStore, eventID: UInt64, journal: [String] = [], excluded: [String], to url: URL,
                             storage: SecureStorage.Context, repair: IndexRepair? = nil, checkCancellation: () throws -> Void = {}) throws -> Int {
        try checkCancellation()
        let key = try storage.databaseKey(for: url)
        return try IndexDatabaseFiles.withAccess(to: url, .exclusive, checkCancellation: checkCancellation) { files in
            try store.persist { columns in
                // Older readers cannot resume a partial repair. An empty journal makes them rescan it.
                let metadata = Metadata(journal: repair == nil ? journal : [], roots: columns.roots.map { Root(id: $0.id, path: $0.path) },
                                        excluded: excluded, entries: columns.count, nameBytes: columns.names.count)
                return try files.write(key: key, rebuilding: columns.databaseRevision == nil) { database, creating in
                    try commit(columns, metadata: metadata, eventID: eventID, repair: repair, in: database, creating: creating,
                               checkCancellation: checkCancellation)
                }
            }
        }
    }

    /// Materialize a complete checkpoint using the same bounded transactions as automatic maintenance.
    /// The release workload uses this barrier so every deferred base and rollback-journal write is charged.
    package static func foldPendingChanges(in url: URL, storage: SecureStorage.Context,
                                           checkCancellation: () throws -> Void = {}) throws {
        let key = try storage.databaseKey(for: url)
        try IndexDatabaseFiles.withAccess(to: url, .exclusive, checkCancellation: checkCancellation) { _ in
            let database = try IndexDatabase(file: url, key: key)
            try IndexDeltaLog(database: database).makeRoom(for: nil, checkCancellation: checkCancellation)
        }
    }

    private static func commit(_ columns: borrowing IndexStore.Storage, metadata: Metadata, eventID: UInt64, repair: IndexRepair?,
                               in database: IndexDatabase, creating: Bool, checkCancellation: () throws -> Void) throws -> IndexStore.Commit {
        let needsSnapshot = creating || columns.databaseRevision == nil
        let previous = needsSnapshot ? nil : try read(Checkpoint.self, .checkpoint, in: database)
        let diverged = !needsSnapshot && columns.databaseRevision != previous?.revision
        let log = IndexDeltaLog(database: database)
        var batch: IndexDeltaBatch?
        if !needsSnapshot && !diverged {
            batch = try columns.deltaBatch(checkCancellation: checkCancellation)
            // A dense change can go straight to the base once earlier patches have been folded.
            try log.makeRoom(for: batch, checkCancellation: checkCancellation)
        }
        return try database.transaction(writing: true) {
            try checkCancellation()
            if creating {
                try database.execute("CREATE TABLE metadata(id INTEGER PRIMARY KEY, data BLOB NOT NULL)")
                try database.execute("CREATE TABLE blocks(col INTEGER, part INTEGER, data BLOB NOT NULL, PRIMARY KEY(col, part)) WITHOUT ROWID")
                try log.create()
            } else {
                try log.removeLegacyLookup()
                if needsSnapshot || diverged {
                    try log.clear()
                    if needsSnapshot { try database.execute("DELETE FROM blocks") }
                }
            }
            let submitted: Int
            if let batch {
                try log.append(batch, checkCancellation: checkCancellation)
                submitted = batch.entries.reduce(0) { $0 + $1.patch.data.count }
            } else {
                submitted = try writeColumns(columns, in: database, snapshot: needsSnapshot, diverged: diverged,
                                             checkCancellation: checkCancellation)
            }
            try checkCancellation()
            let previousConfiguration = needsSnapshot ? nil : try read(Metadata.self, .configuration, in: database)
            let configurationChanged = metadata != previousConfiguration
            if !needsSnapshot, !diverged, submitted == 0, !configurationChanged, let previous, previous.eventID == eventID, previous.repair == repair {
                return IndexStore.Commit(revision: previous.revision, columnBytes: 0)
            }
            if configurationChanged { try write(metadata, .configuration, in: database) }
            let checkpoint = Checkpoint(revision: UUID(), eventID: eventID, repair: repair)
            try write(checkpoint, .checkpoint, in: database)
            return IndexStore.Commit(revision: checkpoint.revision, columnBytes: submitted)
        }
    }

    /// Two running copies can have different row IDs. Reconcile all blocks on a revision conflict,
    /// including obsolete tails, but let SQLite retain every identical block in place.
    private static func writeColumns(_ columns: borrowing IndexStore.Storage, in database: IndexDatabase,
                                     snapshot: Bool, diverged: Bool, checkCancellation: () throws -> Void) throws -> Int {
        let sql = diverged
            ? "INSERT INTO blocks VALUES(?, ?, ?) ON CONFLICT(col, part) DO UPDATE SET data = excluded.data WHERE data <> excluded.data"
            : "INSERT OR REPLACE INTO blocks VALUES(?, ?, ?)"
        let update = try database.prepare(sql)
        let trim = diverged ? try database.prepare("DELETE FROM blocks WHERE col = ? AND part >= ?") : nil
        return try columns.writeRanges(all: snapshot || diverged, wholeBlocks: true, trim: { column, blockCount in
            guard let trim else { return }
            try trim.integer(column, at: 1)
            try trim.integer(blockCount, at: 2)
            try trim.run()
        }) { column, part, _, bytes in
            try checkCancellation()
            try update.integer(column, at: 1)
            try update.integer(part, at: 2)
            try update.write(bytes: bytes, at: 3)
        }
    }

    static func loadForStartup(from url: URL, storage: SecureStorage.Context, importingPreviousIndex: Bool,
                               checkCancellation: @escaping () throws -> Void = {}) throws -> (IndexStore, Header) {
        try checkCancellation()
        return try IndexDatabaseFiles.withAccess(to: url, .exclusive, checkCancellation: checkCancellation) { files in
            try files.sweepStaleTemporaries()
            var info = stat()
            if importingPreviousIndex, url.lastPathComponent == cacheName, lstat(url.path, &info) < 0, errno == ENOENT {
                let v9 = storage.url(fileName(forVersion: 9))
                if lstat(v9.path, &info) == 0 || errno != ENOENT {
                    let loaded = try loadDatabase(from: v9, storage: storage, version: 9, checkCancellation: checkCancellation)
                    loaded.0.write { $0.databaseRevision = nil }
                    return loaded
                }
                let previous = url.deletingLastPathComponent().appending(path: fileName(forVersion: 8))
                return try LegacyIndexSnapshot.load(from: previous, storage: storage, checkCancellation: checkCancellation)
            }
            return try loadDatabase(from: url, storage: storage, checkCancellation: checkCancellation)
        }
    }

    package static func load(from url: URL, storage: SecureStorage.Context,
                             checkCancellation: @escaping () throws -> Void = {}) throws -> (IndexStore, Header) {
        try checkCancellation()
        return try IndexDatabaseFiles.withAccess(to: url, .shared, checkCancellation: checkCancellation) { _ in
            try loadDatabase(from: url, storage: storage, checkCancellation: checkCancellation)
        }
    }

    private static func loadDatabase(from url: URL, storage: SecureStorage.Context, version: UInt32 = Self.version,
                                     checkCancellation: @escaping () throws -> Void) throws -> (IndexStore, Header) {
        try checkCancellation()
        let database = try IndexDatabase(file: url, key: storage.databaseKey(for: url))
        return try database.transaction(writing: false) {
            let metadata = try read(Metadata.self, .configuration, in: database)
            let checkpoint = try read(Checkpoint.self, .checkpoint, in: database)
            try metadata.validate(fileBytes: database.fileSize(), expectedVersion: version)
            var header = metadata.header(at: checkpoint.eventID)
            if let repair = checkpoint.repair {
                guard (0...metadata.entries).contains(repair.nextEntry), repair.journal.count <= 10_000,
                      repair.journal.allSatisfy({ $0.utf8.count <= 1 << 20 }) else {
                    throw IndexDatabase.Failure.invalidIndex
                }
                header.repair = repair
                header.journal = repair.journal
            }
            let store = IndexStore()
            try store.write { columns in
                let query = try database.prepare("SELECT col, part, data FROM blocks ORDER BY col, part")
                let patches = version == 9 ? [:] : try IndexDeltaLog(database: database).replay(checkCancellation: checkCancellation)
                var reader = try BlockReader(query, patches: patches, checkCancellation: checkCancellation)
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
                columns.roots = header.roots
                guard try validStructure(columns, checkCancellation: checkCancellation) else { throw IndexDatabase.Failure.invalidIndex }
                columns.recountDeletedEntries()
                columns.databaseRevision = checkpoint.revision
                columns.clearCommittedBlocks()
            }
            return (store, header)
        }
    }

    private struct BlockReader {
        let blocks: IndexDatabase.Statement
        let checkCancellation: () throws -> Void
        private var hasRow: Bool
        private var patches: [IndexDeltaBatch.Block: [Data]]
        var finished: Bool { !hasRow && patches.isEmpty }

        init(_ blocks: IndexDatabase.Statement, patches: [IndexDeltaBatch.Block: [Data]], checkCancellation: @escaping () throws -> Void) throws {
            self.checkCancellation = checkCancellation
            self.blocks = blocks
            self.patches = patches
            hasRow = try blocks.next()
        }

        mutating func load<T>(_ column: IndexField, count: Int) throws -> IndexColumn<T> {
            let headroom = IndexColumn<T>.growthHeadroom(for: count)
            let values = try ContiguousArray<T>(unsafeUninitializedCapacity: count + headroom) { buffer, initialized in
                let capacity = IndexColumn<T>.blockCapacity
                while initialized < count {
                    try checkCancellation()
                    let elements = min(capacity, count - initialized)
                    let key = IndexDeltaBatch.Block(field: column.rawValue, part: initialized / capacity)
                    guard let base = buffer.baseAddress else { throw IndexDatabase.Failure.invalidIndex }
                    let destination = UnsafeMutableRawBufferPointer(start: base + initialized, count: elements * MemoryLayout<T>.stride)
                    let matches = try hasRow && blocks.integer(at: 0) == key.field && blocks.integer(at: 1) == key.part
                    if let edits = patches.removeValue(forKey: key) {
                        var block = matches ? try blocks.data(at: 2) : Data()
                        for edit in edits { try IndexBlockPatch.apply(edit, to: &block) }
                        guard block.count == destination.count else { throw IndexDatabase.Failure.invalidIndex }
                        _ = block.copyBytes(to: destination)
                    } else {
                        guard matches else { throw IndexDatabase.Failure.invalidIndex }
                        try blocks.copyBytes(at: 2, into: destination)
                    }
                    initialized += elements
                    if matches { hasRow = try blocks.next() }
                }
            }
            return IndexColumn(values)
        }
    }

    /// Authentication protects bytes, not the invariants of an index saved by an earlier build.
    /// Check offsets and links before search can dereference them or walk an ancestor chain.
    static func validStructure(_ store: borrowing IndexStore.Storage, checkCancellation: () throws -> Void) throws -> Bool {
        let count = store.count
        guard count <= Int32.max else { return false }
        func validLink(_ id: Int32) -> Bool { id == -1 || (id >= 0 && Int(id) < count) }
        var roots = Set<Int32>()
        for root in store.roots {
            guard root.id >= 0, Int(root.id) < count, roots.insert(root.id).inserted,
                  store.parent[Int(root.id)] == -1,
                  store.flags[Int(root.id)] & IndexStore.Flag.directory != 0 else { return false }
        }
        var nameEnd = 0
        for i in 0..<count {
            if i.isMultiple(of: validationBatchSize) { try checkCancellation() }
            let parent = store.parent[i]
            guard (parent == -1 && roots.contains(Int32(i))) || (parent >= 0 && Int(parent) < i),
                  validLink(store.firstChild[i]), validLink(store.nextSibling[i]),
                  Int(store.nameStart[i]) == nameEnd,
                  store.size[i] >= 0, store.allocated[i] >= 0 else { return false }
            nameEnd += Int(store.nameLength[i])
            guard nameEnd <= store.names.count else { return false }
            if parent >= 0, !store.isDirectory(parent) { return false }
        }
        guard nameEnd == store.names.count, store.roots.allSatisfy({ root in
            let i = Int(root.id), start = Int(store.nameStart[i])
            return root.path.utf8.elementsEqual(store.names[start..<(start + Int(store.nameLength[i]))])
        }) else { return false }
        return try validChildLists(store, checkCancellation: checkCancellation)
    }

    private static let validationBatchSize = 4096

    private static func validChildLists(_ store: borrowing IndexStore.Storage, checkCancellation: () throws -> Void) throws -> Bool {
        var linked = [Bool](repeating: false, count: store.count)
        var visited = 0
        for i in 0..<store.count {
            if i.isMultiple(of: validationBatchSize) { try checkCancellation() }
            guard store.firstChild[i] >= 0 else { continue }
            var child = store.firstChild[i]
            var names = Set<ContiguousArray<UInt8>>()
            while child >= 0 {
                visited += 1
                if visited.isMultiple(of: validationBatchSize) { try checkCancellation() }
                let id = Int(child)
                guard !linked[id], store.isLive(child) == store.isLive(Int32(i)), store.parent[id] == Int32(i) else { return false }
                let start = Int(store.nameStart[id]), length = Int(store.nameLength[id])
                let name = ContiguousArray(store.names[start..<(start + length)])
                guard !name.isEmpty, !name.contains(0), !name.contains(UInt8(ascii: "/")),
                      !name.elementsEqual(".".utf8), !name.elementsEqual("..".utf8),
                      names.insert(name).inserted else { return false }
                linked[id] = true
                child = store.nextSibling[id]
            }
        }
        return (0..<store.count).allSatisfy {
            store.parent[$0] == -1 || linked[$0] || store.flags[$0] & IndexStore.Flag.deleted != 0
        }
    }
}

nonisolated extension IndexStore.Storage {
    fileprivate func deltaBatch(checkCancellation: () throws -> Void) throws -> IndexDeltaBatch? {
        var batch = IndexDeltaBatch()
        do {
            _ = try writeRanges(all: false, wholeBlocks: false, trim: { _, _ in }) { field, part, offset, bytes in
                try checkCancellation()
                try batch.append(field: field, part: part, offset: offset, bytes: bytes)
            }
        } catch is IndexDeltaBatch.TooLarge { return nil }
        return batch
    }

    fileprivate func writeRanges(all: Bool, wholeBlocks: Bool, trim: (Int, Int) throws -> Void,
                                 _ write: (Int, Int, Int, UnsafeRawBufferPointer) throws -> Void) throws -> Int {
        var submitted = 0
        func column<T>(_ field: IndexField, _ values: IndexColumn<T>) throws {
            try trim(field.rawValue, values.blockCount)
            try values.writeRanges(all: all, wholeBlocks: wholeBlocks) { part, offset, bytes in
                try write(field.rawValue, part, offset, bytes)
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
