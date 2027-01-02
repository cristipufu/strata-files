import Foundation
import os
#if canImport(StrataModel)
import StrataModel
#endif

/// The durable search index. Each committed revision owns its columns and replay checkpoint together.
nonisolated package enum IndexPersistence {
    package static let version: UInt32 = 11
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
        // A direct upgrade from v8 or v9 can still import its index until a newer database exists.
        var info = stat()
        let awaitingDatabase = preservingImport && [cacheName, fileName(forVersion: 10)].allSatisfy {
            lstat(storage.url($0).path, &info) < 0 && errno == ENOENT
        }
        for name in supersededCacheNames {
            if awaitingDatabase && (name == fileName(forVersion: 8) || name == fileName(forVersion: 9)) { continue }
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
        let fileDetail: IndexFileDetail?
        let folderCount: Int?

        func header(at eventID: UInt64) -> Header {
            Header(eventID: eventID, journal: journal, roots: roots.map { ($0.id, $0.path) }, excluded: excluded)
        }

        func validate(fileBytes: Int, expectedVersion: UInt32) throws {
            guard version == expectedVersion, (version >= 11 ? fileDetail != nil : fileDetail == nil),
                  journal.count <= 10_000, roots.count <= 10_000,
                  journal.allSatisfy({ $0.utf8.count <= 1 << 20 }), roots.allSatisfy({ $0.path.utf8.count <= 1 << 20 }),
                  excluded.count <= 1_024, excluded.allSatisfy({ $0.utf8.count <= Int(PATH_MAX) }),
                  entries >= 0, entries <= Int32.max, nameBytes >= 0, nameBytes <= UInt32.max,
                  (folderCount != nil) == (fileDetail == .searchableFiles) else { throw IndexDatabase.Failure.invalidIndex }
            let totals = folderCount ?? entries
            // Links, names and flags take 28 fixed bytes per row. Compact sizes use
            // two 32-bit words plus any 64-bit slots referenced by those words.
            let minimumRowBytes = fileDetail == .searchableFiles ? 36 : 44
            guard totals >= roots.count, totals <= entries,
                  entries * minimumRowBytes + totals * 4 + nameBytes <= fileBytes else { throw IndexDatabase.Failure.invalidIndex }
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
                                        excluded: excluded, entries: columns.count, nameBytes: columns.names.count,
                                        fileDetail: columns.fileDetail, folderCount: columns.sizes.folderCount)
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
                               fileDetail: IndexFileDetail = .allFiles, checkCancellation: @escaping () throws -> Void = {}) throws -> (IndexStore, Header) {
        try checkCancellation()
        return try IndexDatabaseFiles.withAccess(to: url, .exclusive, checkCancellation: checkCancellation) { files in
            try files.sweepStaleTemporaries()
            var info = stat()
            if importingPreviousIndex, url.lastPathComponent == cacheName, lstat(url.path, &info) < 0, errno == ENOENT {
                for version: UInt32 in [10, 9] {
                    let source = storage.url(fileName(forVersion: version))
                    guard lstat(source.path, &info) == 0 || errno != ENOENT else { continue }
                    // The exclusive lock above covers this entire private directory, including earlier formats.
                    let loaded = try loadDatabase(from: source, storage: storage, version: version,
                                                  fileDetail: fileDetail, checkCancellation: checkCancellation)
                    loaded.0.write { $0.databaseRevision = nil }
                    return loaded
                }
                let previous = url.deletingLastPathComponent().appending(path: fileName(forVersion: 8))
                return try LegacyIndexSnapshot.load(from: previous, storage: storage, checkCancellation: checkCancellation)
            }
            return try loadDatabase(from: url, storage: storage, fileDetail: fileDetail, checkCancellation: checkCancellation)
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
                                     fileDetail: IndexFileDetail = .allFiles, checkCancellation: @escaping () throws -> Void) throws -> (IndexStore, Header) {
        try checkCancellation()
        let database = try IndexDatabase(file: url, key: storage.databaseKey(for: url))
        return try database.transaction(writing: false) {
            let metadata = try read(Metadata.self, .configuration, in: database)
            let checkpoint = try read(Checkpoint.self, .checkpoint, in: database)
            try metadata.validate(fileBytes: database.fileSize(), expectedVersion: version)
            var header = metadata.header(at: checkpoint.eventID)
            if let repair = checkpoint.repair {
                guard repair.isValid(entryCount: metadata.entries), repair.journal.count <= 10_000,
                      repair.journal.allSatisfy({ $0.utf8.count <= 1 << 20 }) else {
                    throw IndexDatabase.Failure.invalidIndex
                }
                header.repair = repair
                header.journal = repair.journal
            }
            let saved = metadata.fileDetail ?? .allFiles
            let converting = saved == .allFiles && fileDetail == .searchableFiles
            let store = IndexStore(fileDetail: converting ? .searchableFiles : saved)
            try store.write { columns in
                let patches = version == 9 ? [:] : try IndexDeltaLog(database: database).replay(checkCancellation: checkCancellation)
                var reader = try IndexBlockReader(database, patches: patches, topologyFirst: converting, checkCancellation: checkCancellation)
                columns.roots = header.roots
                if converting {
                    try importFlatIndex(&columns, reader: &reader, metadata: metadata, header: &header,
                                        checkCancellation: checkCancellation)
                } else {
                    try loadValues(&columns, reader: &reader, metadata: metadata)
                    columns.databaseRevision = checkpoint.revision
                }
                guard reader.finished,
                      try columns.sizes.restoreOffsets(from: columns.flags, checkCancellation: checkCancellation),
                      try validStructure(&columns, checkCancellation: checkCancellation)
                else { throw IndexDatabase.Failure.invalidIndex }
                columns.recountDeletedEntries()
                columns.clearCommittedBlocks()
            }
            return (store, header)
        }
    }

    private static func loadValues(_ columns: inout IndexStore.Storage, reader: inout IndexBlockReader, metadata: Metadata) throws {
        columns.parent = try reader.load(.parent, count: metadata.entries)
        columns.firstChild = try reader.load(.firstChild, count: metadata.entries)
        columns.nextSibling = try reader.load(.nextSibling, count: metadata.entries)
        columns.nameStart = try reader.load(.nameStart, count: metadata.entries)
        columns.nameLength = try reader.load(.nameLength, count: metadata.entries)
        let totalCount = metadata.folderCount ?? metadata.entries
        if metadata.folderCount == nil {
            columns.sizes.totals.bytes = IndexByteColumn(flat: try reader.load(.size, count: totalCount))
            columns.sizes.totals.allocated = IndexByteColumn(flat: try reader.load(.allocated, count: totalCount))
        }
        columns.sizes.totals.files = try reader.load(.fileCount, count: totalCount)
        columns.mtime = try reader.load(.mtime, count: metadata.entries)
        columns.fileKey = try reader.load(.fileKey, count: metadata.entries)
        columns.flags = try reader.load(.flags, count: metadata.entries)
        columns.names = try reader.load(.names, count: metadata.nameBytes)
        guard metadata.folderCount != nil else { return }
        let fileCount = metadata.entries - totalCount
        columns.sizes.totals.bytes = try reader.loadSizes(.folderBytes, .wideFolderBytes, count: totalCount)
        columns.sizes.totals.allocated = try reader.loadSizes(.folderAllocated, .wideFolderAllocated, count: totalCount)
        columns.sizes.files.bytes = try reader.loadSizes(.fileBytes, .wideFileBytes, count: fileCount)
        columns.sizes.files.allocated = try reader.loadSizes(.fileAllocated, .wideFileAllocated, count: fileCount)
    }

    private static func importFlatIndex(_ columns: inout IndexStore.Storage, reader: inout IndexBlockReader,
                                        metadata: Metadata, header: inout Header, checkCancellation: () throws -> Void) throws {
        let mapping = try reader.withFlatTopology(roots: header.roots, count: metadata.entries, nameBytes: metadata.nameBytes) { source in
            try validateLinks(source, detail: .allFiles, checkCancellation: checkCancellation)
            let mapping = try IndexCompaction(source, detail: .allFiles, summarizing: true, checkCancellation: checkCancellation)
            try mapping.packTopology(from: source, into: &columns, checkCancellation: checkCancellation)
            return mapping
        }
        try reader.importValues(into: &columns, mapping: mapping)
        header.roots = columns.roots
        header.repair = header.repair?.remapped(mapping.position)
    }

    /// Authentication protects bytes, not the invariants of an index saved by an earlier build.
    /// Check offsets and links before search can dereference them or walk an ancestor chain.
    static func validStructure(_ store: inout IndexStore.Storage, checkCancellation: () throws -> Void) throws -> Bool {
        let count = store.count
        guard store.sizes.count == count, store.fileKey.count == count, store.mtime.count == count else { return false }
        for i in 0..<count {
            if i.isMultiple(of: validationBatchSize) { try checkCancellation() }
            let size = store.sizes[i]
            guard size.bytes >= 0, size.allocated >= 0 else { return false }
        }
        let detail = store.fileDetail
        let reused = try store.withTopology { source in
            let reused = try validateNames(source, detail: detail, checkCancellation: checkCancellation)
            try validateLinks(source, detail: detail, checkCancellation: checkCancellation)
            return reused
        }
        store.nameCache = IndexNameCache(reusedBytes: reused)
        return true
    }

    private static func validateNames(_ store: borrowing IndexTopology, detail: IndexFileDetail,
                                      checkCancellation: () throws -> Void) throws -> Int {
        guard store.nameStart.count == store.count, store.nameLength.count == store.count else { throw IndexDatabase.Failure.invalidIndex }
        var layout = IndexNameLayout(detail, available: store.names.count)
        for i in 0..<store.count {
            if i.isMultiple(of: validationBatchSize) { try checkCancellation() }
            guard layout.accepts(offset: store.nameStart[i], length: store.nameLength[i]) else {
                throw IndexDatabase.Failure.invalidIndex
            }
        }
        guard layout.byteCount == store.names.count else { throw IndexDatabase.Failure.invalidIndex }
        return layout.reusedBytes
    }

    /// The block reader checks flat name ranges as it streams them. Other loads
    /// check the saved ranges in validateNames before walking links.
    private static func validateLinks(_ store: borrowing IndexTopology, detail: IndexFileDetail,
                                      checkCancellation: () throws -> Void) throws {
        let count = store.count
        guard count <= Int32.max, store.flags.count == count, store.firstChild.count == count,
              store.nextSibling.count == count else { throw IndexDatabase.Failure.invalidIndex }
        func validLink(_ id: Int32) -> Bool { id == -1 || (id >= 0 && Int(id) < count) }
        var roots = Set<Int32>()
        for root in store.roots {
            guard root.id >= 0, Int(root.id) < count, roots.insert(root.id).inserted,
                  store.parent[Int(root.id)] == -1, store.nextSibling[Int(root.id)] == -1,
                  store.flags[Int(root.id)] & IndexStore.Flag.directory != 0 else { throw IndexDatabase.Failure.invalidIndex }
        }
        for i in 0..<count {
            if i.isMultiple(of: validationBatchSize) { try checkCancellation() }
            let parent = store.parent[i]
            guard (parent == -1 && roots.contains(Int32(i))) || (parent >= 0 && Int(parent) < i),
                  validLink(store.firstChild[i]), validLink(store.nextSibling[i]) else { throw IndexDatabase.Failure.invalidIndex }
            if parent >= 0, !store.isDirectory(parent) { throw IndexDatabase.Failure.invalidIndex }
            let id = Int32(i)
            let directory = store.isDirectory(id)
            if store.flags[i] & IndexStore.Flag.generated != 0, !directory || !store.isNoise(id) { throw IndexDatabase.Failure.invalidIndex }
            let summarized = store.flags[i] & IndexStore.Flag.summarized != 0
            let shouldSummarize = detail == .searchableFiles && directory && parent >= 0
                && (store.isNoise(id) || store.isOpaquePackage(id))
            guard summarized == shouldSummarize else { throw IndexDatabase.Failure.invalidIndex }
            if summarized {
                if store.flags[i] & IndexStore.Flag.unknownDirectAllocation != 0,
                   store.flags[i] & IndexStore.Flag.unknownAllocation == 0 { throw IndexDatabase.Failure.invalidIndex }
            } else if store.flags[i] & IndexStore.Flag.unknownDirectAllocation != 0
                        || (parent >= 0 && store.flags[Int(parent)] & IndexStore.Flag.summarized != 0) { throw IndexDatabase.Failure.invalidIndex }
        }
        guard store.roots.allSatisfy({ root in
            let i = Int(root.id), start = Int(store.nameStart[i])
            return root.path.utf8.elementsEqual(store.names[start..<(start + Int(store.nameLength[i]))])
        }) else { throw IndexDatabase.Failure.invalidIndex }
        guard try validChildLists(store, checkCancellation: checkCancellation) else { throw IndexDatabase.Failure.invalidIndex }
    }

    private static let validationBatchSize = 4096

    private struct SiblingName: Hashable {
        let bytes: UnsafeBufferPointer<UInt8>

        static func == (left: Self, right: Self) -> Bool { left.bytes.elementsEqual(right.bytes) }
        func hash(into hasher: inout Hasher) { hasher.combine(bytes: UnsafeRawBufferPointer(bytes)) }
    }

    private static func validChildLists(_ store: borrowing IndexTopology, checkCancellation: () throws -> Void) throws -> Bool {
        var linked = IndexBitSet(capacity: store.count)
        var visited = 0
        for i in 0..<store.count {
            if i.isMultiple(of: validationBatchSize) { try checkCancellation() }
            guard store.firstChild[i] >= 0 else { continue }
            var child = store.firstChild[i]
            let onlyChild = store.nextSibling[Int(child)] < 0
            // Borrow slices for one sibling list. A wide folder must not copy every
            // name a second time just to check that it is unique.
            var names = Set<SiblingName>()
            while child >= 0 {
                visited += 1
                if visited.isMultiple(of: validationBatchSize) { try checkCancellation() }
                let id = Int(child)
                guard linked.insert(id), store.isLive(child) == store.isLive(Int32(i)), store.parent[id] == Int32(i) else { return false }
                let bytes = store.name(id)
                let name = SiblingName(bytes: bytes)
                guard !bytes.isEmpty, !bytes.contains(0), !bytes.contains(UInt8(ascii: "/")),
                      !bytes.elementsEqual(".".utf8), !bytes.elementsEqual("..".utf8),
                      onlyChild || names.insert(name).inserted else { return false }
                child = store.nextSibling[id]
            }
        }
        for i in 0..<store.count {
            if i.isMultiple(of: validationBatchSize) { try checkCancellation() }
            if store.parent[i] >= 0, !linked.contains(i), store.isLive(Int32(i)) { return false }
        }
        return true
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
        let flat = fileDetail == .allFiles
        try column(.size, flat ? sizes.totals.bytes.wide : [])
        try column(.allocated, flat ? sizes.totals.allocated.wide : [])
        try column(.fileCount, sizes.totals.files)
        try column(.mtime, mtime)
        try column(.fileKey, fileKey)
        try column(.flags, flags)
        try column(.names, names)
        func byteCounts(_ field: IndexField, _ wide: IndexField, _ values: IndexByteColumn) throws {
            try column(field, values.words)
            try column(wide, flat ? [] : values.wide)
        }
        try byteCounts(.folderBytes, .wideFolderBytes, sizes.totals.bytes)
        try byteCounts(.folderAllocated, .wideFolderAllocated, sizes.totals.allocated)
        try byteCounts(.fileBytes, .wideFileBytes, sizes.files.bytes)
        try byteCounts(.fileAllocated, .wideFileAllocated, sizes.files.allocated)
        return submitted
    }
}
