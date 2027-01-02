import CryptoKit
import Foundation
import Testing
import Synchronization
@testable import StrataIndex
import StrataModel

struct IndexTransactionTests {
    private func context(_ tree: TestTree, _ folder: String, key: SymmetricKey = SymmetricKey(size: .bits256)) -> SecureStorage.Context {
        SecureStorage.Context(directory: tree.url(folder), caches: tree.url(folder + "/Caches"), key: key)
    }

    private func index(entries: Int) -> IndexStore {
        let store = IndexStore()
        store.write { columns in
            let root = columns.addRoot(path: "/project", mtime: 0)
            var names: [UInt8] = [], files: [ScannedItem] = []
            for n in 0..<entries {
                let name = Array("file-\(n).swift".utf8)
                files.append(ScannedItem(nameOffset: names.count, nameLength: name.count, isDirectory: false,
                                         isPackage: false, isSymlink: false, isHidden: false, isMountPoint: false,
                                         size: 12, mtime: 1, allocatedSize: 4096))
                names.append(contentsOf: name)
            }
            names.withUnsafeBytes { _ = columns.appendChildren(files, nameBuffer: $0, of: root) }
            columns.aggregate()
        }
        return store
    }

    private func pendingBytes(in database: IndexDatabase) throws -> Int {
        let query = try database.prepare("SELECT bytes FROM edit_budget WHERE id=1")
        let found = try query.next()
        try #require(found)
        return try query.integer(at: 0)
    }

    /// Count changed physical database pages, including SQLite's own bookkeeping and encryption.
    private func changedBytes(_ before: Data, _ after: Data) -> Int {
        let page = 4096
        let overlap = min(before.count, after.count)
        return stride(from: 0, to: overlap, by: page).reduce(abs(before.count - after.count)) { count, offset in
            let range = offset..<min(overlap, offset + page)
            return count + (before[range] == after[range] ? 0 : range.count)
        }
    }

    @Test(arguments: [12_000, 120_000])
    func oneEditAndRepeatedRewindsHaveBoundedWriteVolume(entries: Int) throws {
        let tree = try TestTree("state/")
        let storage = context(tree, "state"), file = storage.url(IndexPersistence.cacheName)
        let store = index(entries: entries)
        func save(_ cursor: UInt64) throws -> Int {
            try IndexPersistence.save(store, eventID: cursor, excluded: [], to: file, storage: storage)
        }
        #expect(try save(100) > entries * 48)
        let baseline = try Data(contentsOf: file)
        #expect(baseline.range(of: Data("file-100.swift".utf8)) == nil)
        #expect(!baseline.starts(with: Data("SQLite format 3".utf8)))
        store.write { columns in
            for stamp in 2...21 { columns.mtime[5001] = UInt32(stamp) }
        }
        #expect(try save(150) == 8)
        let edited = try Data(contentsOf: file)
        #expect(changedBytes(baseline, edited) <= 64 * 1024)
        #expect(try save(90) == 0)
        let rewound = try Data(contentsOf: file)
        #expect(changedBytes(edited, rewound) <= 16 * 1024)
        #expect(try save(90) == 0)
        #expect(try Data(contentsOf: file) == rewound)
        let (loaded, header) = try IndexPersistence.load(from: file, storage: storage)
        #expect(header.eventID == 90 && loaded.read { $0.mtime[5001] } == 21)
    }

    @Test func denseUpdatesPreservePreviouslyCommittedSparseChangesAndStayWithinTheBacklogLimit() throws {
        let tree = try TestTree("state/")
        let storage = context(tree, "state"), file = storage.url(IndexPersistence.cacheName)
        let store = index(entries: 120_000)
        try IndexPersistence.save(store, eventID: 1, excluded: [], to: file, storage: storage)
        store.write { $0.fileKey[110_000] = 77 }
        try IndexPersistence.save(store, eventID: 2, excluded: [], to: file, storage: storage)
        store.write { columns in
            for i in 1..<columns.count {
                columns.sizes[i].bytes = 10
                columns.sizes[i].allocated = 8192
                columns.mtime[i] = 5
            }
        }
        try IndexPersistence.save(store, eventID: 3, excluded: [], to: file, storage: storage)
        let (loaded, header) = try IndexPersistence.load(from: file, storage: storage)
        #expect(header.eventID == 3)
        #expect(loaded.read { $0.fileKey[110_000] == 77 && $0.sizes[12].bytes == 10 && $0.sizes[118_000].allocated == 8192 && $0.mtime[1] == 5 })
        let db = try IndexDatabase(file: file, key: storage.databaseKey(for: file))
        #expect(try pendingBytes(in: db) == 0)
    }

    @Test func repeatingACheckpointLeavesPendingEditsAloneWhenTheyNeedNoMoreSpace() throws {
        let tree = try TestTree("state/")
        let storage = context(tree, "state"), file = storage.url(IndexPersistence.cacheName)
        let store = index(entries: 120_000)
        try IndexPersistence.save(store, eventID: 1, excluded: [], to: file, storage: storage)
        for stamp: UInt32 in 2...6 {
            store.write { columns in
                for index in 0..<columns.count { columns.mtime[index] = stamp }
            }
            try IndexPersistence.save(store, eventID: UInt64(stamp), excluded: [], to: file, storage: storage)
        }
        let database = try IndexDatabase(file: file, key: storage.databaseKey(for: file))
        let pending = try pendingBytes(in: database)
        try #require(pending > IndexDeltaLog.maximumBacklog / 2)
        let durable = try Data(contentsOf: file)
        try IndexPersistence.save(store, eventID: 6, excluded: [], to: file, storage: storage)
        #expect(try pendingBytes(in: database) == pending)
        #expect(try Data(contentsOf: file) == durable)
    }

    @Test func successiveNearLimitBatchesReserveRoomBeforeAdvancingTheCheckpoint() throws {
        let tree = try TestTree("state/")
        let storage = context(tree, "state"), file = storage.url(IndexPersistence.cacheName)
        let store = index(entries: 120_000)
        try IndexPersistence.save(store, eventID: 1, excluded: [], to: file, storage: storage)
        let observer = try IndexDatabase(file: file, key: storage.databaseKey(for: file))
        for value: Int64 in 2...5 {
            store.write { columns in
                for index in 0..<columns.count {
                    columns.sizes[index].bytes = value
                    columns.sizes[index].allocated = value * 4096
                }
            }
            try IndexPersistence.save(store, eventID: UInt64(value), excluded: [], to: file, storage: storage)
            let pending = try pendingBytes(in: observer)
            #expect(pending > 0 && pending <= IndexDeltaLog.maximumBacklog)
            let (loaded, header) = try IndexPersistence.load(from: file, storage: storage)
            #expect(header.eventID == UInt64(value))
            #expect(loaded.read { $0.sizes[1].bytes == value && $0.sizes[120_000].allocated == value * 4096 })
        }
    }

    @Test func aFailedCheckpointRollsBackItsBlocksAndRetriesThem() throws {
        let tree = try TestTree("state/")
        let storage = context(tree, "state"), file = storage.url(IndexPersistence.cacheName)
        let store = index(entries: 10)
        try IndexPersistence.save(store, eventID: 1, excluded: [], to: file, storage: storage)
        let database = try IndexDatabase(file: file, key: storage.databaseKey(for: file))
        try database.execute("CREATE TRIGGER fail BEFORE INSERT ON metadata BEGIN SELECT RAISE(ABORT,'held'); END")
        store.write { $0.mtime[1] = 6 }
        #expect(throws: (any Error).self) {
            try IndexPersistence.save(store, eventID: 2, excluded: [], to: file, storage: storage)
        }
        let (old, header) = try IndexPersistence.load(from: file, storage: storage)
        #expect(header.eventID == 1 && old.read { $0.mtime[1] } == 1)
        try database.execute("DROP TRIGGER fail")
        try IndexPersistence.save(store, eventID: 2, excluded: [], to: file, storage: storage)
        let (updated, committed) = try IndexPersistence.load(from: file, storage: storage)
        #expect(committed.eventID == 2 && updated.read { $0.mtime[1] } == 6)
    }

    @Test func aBusyDatabaseRetriesTheWorkersSaveWithoutAnotherFileEvent() async throws {
        let tree = try TestTree("state/", "project/new.swift")
        let storage = context(tree, "state"), file = storage.url(IndexPersistence.cacheName)
        try IndexPersistence.save(index(entries: 2), eventID: 1, excluded: [], to: file, storage: storage)
        let other = try IndexDatabase(file: file, key: storage.databaseKey(for: file))
        try other.execute("BEGIN IMMEDIATE")
        let timers = Mutex<[@Sendable () -> Void]>([])
        let worker = IndexWorker(watchesChanges: false, schedule: { _, action in timers.withLock { $0.append(action) } })
        let config = IndexConfig(roots: [tree.url("project").path], excluded: [], noise: [], file: file, storage: storage)
        await withCheckedContinuation { done in worker.start(config) { done.resume() } }
        let (_, previous) = try IndexPersistence.load(from: file, storage: storage)
        #expect(previous.eventID == 1)
        try other.execute("ROLLBACK")
        let retry = try #require(timers.withLock { $0.first })
        retry()
        await withCheckedContinuation { done in worker.update(config) { done.resume() } }
        let (loaded, saved) = try IndexPersistence.load(from: file, storage: storage)
        #expect(saved.roots.map(\.path) == config.roots)
        #expect(loaded.read { $0.lookup(tree.url("project/new.swift").path) != nil })
    }

    @Test func cancellingWhileSavingRollsBackAndKeepsThePendingChanges() throws {
        let tree = try TestTree("state/")
        let storage = context(tree, "state"), file = storage.url(IndexPersistence.cacheName)
        let store = index(entries: 12_000)
        try IndexPersistence.save(store, eventID: 1, excluded: [], to: file, storage: storage)
        store.write { $0.sizes[1].bytes = 7; $0.mtime[9000] = 8 }
        var checks = 0
        #expect(throws: CancellationError.self) {
            try IndexPersistence.save(store, eventID: 2, excluded: [], to: file, storage: storage) {
                checks += 1
                if checks == 4 { throw CancellationError() }
            }
        }
        let (previous, cursor) = try IndexPersistence.load(from: file, storage: storage)
        #expect(cursor.eventID == 1 && previous.read { $0.sizes[1].bytes == 12 && $0.mtime[9000] == 1 })
        try IndexPersistence.save(store, eventID: 2, excluded: [], to: file, storage: storage)
        let (retried, checkpoint) = try IndexPersistence.load(from: file, storage: storage)
        #expect(checkpoint.eventID == 2 && retried.read { $0.sizes[1].bytes == 7 && $0.mtime[9000] == 8 })
    }

    @Test func cancelledStartupReleasesTheDatabaseAndThePreviousFormat() throws {
        let tree = try TestTree("state/")
        let storage = context(tree, "state"), file = storage.url(IndexPersistence.cacheName)
        let old = storage.url("index-v8.sealed"), store = index(entries: 12_000)
        try LegacyIndexWriter.save(store, eventID: 77, journal: [], excluded: [], to: old, storage: storage)
        for previous in [true, false] {
            if !previous { try IndexPersistence.save(store, eventID: 78, excluded: [], to: file, storage: storage) }
            var checks = 0
            #expect(throws: CancellationError.self) {
                _ = try IndexPersistence.loadForStartup(from: file, storage: storage, importingPreviousIndex: previous) {
                    checks += 1
                    if checks == 5 { throw CancellationError() }
                }
            }
            let (_, header) = try IndexPersistence.loadForStartup(from: file, storage: storage, importingPreviousIndex: previous)
            #expect(header.eventID == (previous ? 77 : 78))
        }
    }

    @Test func reopeningAfterInterruptedPageWritesRestoresTheLastCommittedIndex() throws {
        let tree = try TestTree("working/", "interrupted/")
        let key = SymmetricKey(size: .bits256)
        let working = context(tree, "working", key: key), interrupted = context(tree, "interrupted", key: key)
        let file = working.url(IndexPersistence.cacheName), copy = interrupted.url(IndexPersistence.cacheName)
        let store = index(entries: 12_000)
        try IndexPersistence.save(store, eventID: 70, excluded: [], to: file, storage: working)
        let connection = try IndexDatabase(file: file, key: working.databaseKey(for: file))
        try connection.execute("PRAGMA cache_size = 3")
        try connection.execute("BEGIN IMMEDIATE")
        defer { try? connection.execute("ROLLBACK") }
        try connection.execute("DELETE FROM metadata")
        try connection.execute("DELETE FROM blocks")
        // Capture exactly what an interrupted process leaves, after dirty pages spill to disk.
        try FileManager.default.copyItem(at: file, to: copy)
        try FileManager.default.copyItem(atPath: file.path + "-journal", toPath: copy.path + "-journal")
        let (recovered, checkpoint) = try IndexPersistence.load(from: copy, storage: interrupted)
        #expect(checkpoint.eventID == 70)
        #expect(recovered.read { $0.lookup("/project/file-11999.swift") } == 12_000)
    }

    @Test func aSmallerRebuiltIndexReturnsUnusedPagesToTheFilesystem() throws {
        let tree = try TestTree("state/")
        let storage = context(tree, "state"), file = storage.url(IndexPersistence.cacheName)
        try IndexPersistence.save(index(entries: 10), eventID: 0, excluded: [], to: file, storage: storage)
        // The URL remembers its old size even after a later transaction grows the database.
        _ = try file.resourceValues(forKeys: [.fileSizeKey])
        try IndexPersistence.save(index(entries: 12_000), eventID: 1, excluded: [], to: file, storage: storage)
        #expect(try IndexPersistence.load(from: file, storage: storage).0.read { $0.count } == 12_001)
        let before = try Data(contentsOf: file).count
        try IndexPersistence.save(index(entries: 10), eventID: 2, excluded: [], to: file, storage: storage)
        let after = try Data(contentsOf: file).count
        #expect(after < before / 4)
        #expect(try IndexPersistence.load(from: file, storage: storage).0.read { $0.count } == 11)
    }

    @Test func competingWritersCannotMixColumnBlocksFromDifferentRevisions() throws {
        let tree = try TestTree("state/")
        let storage = context(tree, "state"), file = storage.url(IndexPersistence.cacheName)
        let first = index(entries: 20)
        try IndexPersistence.save(first, eventID: 1, excluded: [], to: file, storage: storage)
        let (second, _) = try IndexPersistence.load(from: file, storage: storage)
        first.write { $0.mtime[1] = 2 }
        second.write { $0.sizes[2].bytes = 33 }
        try IndexPersistence.save(first, eventID: 2, excluded: [], to: file, storage: storage)
        try IndexPersistence.save(second, eventID: 3, excluded: [], to: file, storage: storage)
        let (latest, cursor) = try IndexPersistence.load(from: file, storage: storage)
        #expect(cursor.eventID == 3 && latest.read { $0.mtime[1] == 1 && $0.sizes[2].bytes == 33 })
    }

    @Test func divergedWritersOnlyChangeTheDatabasePagesThatDiffer() throws {
        let tree = try TestTree("state/")
        let storage = context(tree, "state"), file = storage.url(IndexPersistence.cacheName)
        let first = index(entries: 120_000)
        try IndexPersistence.save(first, eventID: 1, excluded: [], to: file, storage: storage)
        let (second, _) = try IndexPersistence.load(from: file, storage: storage)
        first.write { $0.mtime[1] = 8 }
        try IndexPersistence.save(first, eventID: 2, excluded: [], to: file, storage: storage)
        let observer = try IndexDatabase(file: file, key: storage.databaseKey(for: file))
        // SQLite can elide identical page bytes even when SQL issued an UPDATE. Observe both.
        try observer.execute("CREATE TABLE updated_blocks(col INTEGER, part INTEGER)")
        try observer.execute("CREATE TRIGGER observe_updates AFTER UPDATE ON blocks BEGIN INSERT INTO updated_blocks VALUES (NEW.col, NEW.part); END")
        let before = try Data(contentsOf: file)
        second.write { $0.sizes[5].bytes = 33 }
        try IndexPersistence.save(second, eventID: 3, excluded: [], to: file, storage: storage)
        let after = try Data(contentsOf: file)
        #expect(changedBytes(before, after) <= 128 * 1024)
        let updates = try observer.prepare("SELECT count(*) FROM updated_blocks")
        let counted = try updates.next()
        try #require(counted)
        #expect(try updates.integer(at: 0) == 1)
        let (loaded, header) = try IndexPersistence.load(from: file, storage: storage)
        #expect(header.eventID == 3 && loaded.read { $0.mtime[1] == 1 && $0.sizes[5].bytes == 33 })
    }

    @Test func divergedWritersReconcileLongerShorterAndEmptyColumns() throws {
        let tree = try TestTree("state/")
        let storage = context(tree, "state"), file = storage.url(IndexPersistence.cacheName)
        let empty = IndexStore(), large = index(entries: 12_000)
        try IndexPersistence.save(empty, eventID: 1, excluded: [], to: file, storage: storage)
        try IndexPersistence.save(large, eventID: 2, excluded: [], to: file, storage: storage)
        try IndexPersistence.save(empty, eventID: 3, excluded: [], to: file, storage: storage)
        let (cleared, header) = try IndexPersistence.load(from: file, storage: storage)
        #expect(header.eventID == 3 && cleared.read { $0.count == 0 && $0.names.isEmpty })
        try IndexPersistence.save(large, eventID: 4, excluded: [], to: file, storage: storage)
        let (restored, latest) = try IndexPersistence.load(from: file, storage: storage)
        #expect(latest.eventID == 4 && restored.read { $0.lookup("/project/file-11999.swift") == 12_000 })
    }

    @Test func aPreparedCursorOwnsAndReleasesItsDatabaseConnection() throws {
        let tree = try TestTree("state/")
        let storage = context(tree, "state"), file = storage.url(IndexPersistence.cacheName)
        try IndexPersistence.save(index(entries: 1), eventID: 1, excluded: [], to: file, storage: storage)
        weak var owner: IndexDatabase?
        var cursor: IndexDatabase.Statement? = try {
            let database = try IndexDatabase(file: file, key: storage.databaseKey(for: file))
            owner = database
            return try database.prepare("SELECT 17")
        }()
        #expect(owner != nil)
        #expect(try cursor?.next() == true)
        #expect(try cursor?.integer(at: 0) == 17)
        cursor = nil
        #expect(owner == nil)
    }

    @Test func readersShareDirectoryAccessAndReleaseItOnFailure() throws {
        struct Stop: Error {}
        let tree = try TestTree("state/")
        let folder = tree.url("state"), file = tree.url("state/index.sealed")
        func available(_ flags: Int32) -> Bool {
            let fd = open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NONBLOCK | flags)
            guard fd >= 0 else { return false }
            close(fd)
            return true
        }
        try IndexDatabaseFiles.withAccess(to: file, .shared) { _ in
            #expect(available(O_SHLOCK) && !available(O_EXLOCK))
            #expect(throws: CancellationError.self) {
                try IndexDatabaseFiles.withAccess(to: file, .exclusive, checkCancellation: { throw CancellationError() }) { _ in
                    Issue.record("A writer acquired the directory while a reader held it")
                }
            }
        }
        #expect(throws: Stop.self) {
            try IndexDatabaseFiles.withAccess(to: file, .exclusive) { _ in
                #expect(!available(O_SHLOCK) && !available(O_EXLOCK))
                throw Stop()
            }
        }
        #expect(available(O_EXLOCK))
    }

    @Test func damagedEncryptedPagesAndTransplantedDatabasesAreRejected() throws {
        let tree = try TestTree("state/")
        let storage = context(tree, "state"), file = storage.url(IndexPersistence.cacheName)
        try IndexPersistence.save(index(entries: 500), eventID: 1, excluded: [], to: file, storage: storage)
        let original = try Data(contentsOf: file)
        let sibling = storage.url("another.sealed")
        try original.write(to: sibling)
        #expect(throws: (any Error).self) { try IndexPersistence.load(from: sibling, storage: storage) }
        var damaged = original
        damaged[0] ^= 0x80
        for invalid in [damaged, Data(original.prefix(original.count / 2))] {
            try invalid.write(to: file)
            #expect(throws: (any Error).self) { try IndexPersistence.load(from: file, storage: storage) }
            #expect(try Data(contentsOf: file) == invalid)
        }
    }

    @Test(arguments: [-1, 65_536, Int.max])
    func declaredColumnLengthsMustFitTheDatabaseBeforeAllocation(_ count: Int) throws {
        let tree = try TestTree("state/")
        let storage = context(tree, "state"), file = storage.url(IndexPersistence.cacheName)
        try IndexPersistence.save(index(entries: 5), eventID: 1, excluded: [], to: file, storage: storage)
        let database = try IndexDatabase(file: file, key: storage.databaseKey(for: file))
        let encoded: Data = try {
            let query = try database.prepare("SELECT data FROM metadata WHERE id = 1")
            let found = try query.next()
            try #require(found)
            return try query.data(at: 0)
        }()
        var configuration = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        configuration["entries"] = count
        let malformed = try JSONSerialization.data(withJSONObject: configuration)
        let statement = try database.prepare("UPDATE metadata SET data = ? WHERE id = 1")
        try malformed.withUnsafeBytes { try statement.write(bytes: $0, at: 1) }
        #expect(throws: (any Error).self) { try IndexPersistence.load(from: file, storage: storage) }
    }

    @Test(arguments: ["DELETE FROM blocks WHERE col = 5", "UPDATE blocks SET data = substr(data, 1, 3) WHERE col = 2",
                      "UPDATE blocks SET part = -1 WHERE col = 9", "INSERT INTO blocks VALUES(99, 0, x'01')"])
    func incompleteOrUnexpectedAuthenticatedBlocksRefuseTheWholeIndex(damage: String) throws {
        let tree = try TestTree("state/")
        let storage = context(tree, "state"), file = storage.url(IndexPersistence.cacheName)
        try IndexPersistence.save(index(entries: 5), eventID: 1, excluded: [], to: file, storage: storage)
        try IndexDatabase(file: file, key: storage.databaseKey(for: file)).execute(damage)
        let damaged = try Data(contentsOf: file)
        #expect(throws: (any Error).self) { try IndexPersistence.load(from: file, storage: storage) }
        #expect(throws: (any Error).self) {
            try IndexPersistence.loadForStartup(from: file, storage: storage, importingPreviousIndex: false,
                                                fileDetail: .searchableFiles)
        }
        #expect(try Data(contentsOf: file) == damaged)
    }

    @Test func aRebuildCannotPublishOverAnItemThatArrivedDuringItsFirstSave() throws {
        let tree = try TestTree("state/", "kept")
        let storage = context(tree, "state"), file = storage.url(IndexPersistence.cacheName)
        for alreadyExisted in [false, true] {
            if alreadyExisted { try Data("unreadable index".utf8).write(to: file) }
            let expected = FileIdentity.read(file.path)
            #expect(throws: (any Error).self) {
                try IndexDatabaseFiles.withAccess(to: file, .exclusive) { files in
                    try files.replace(key: storage.databaseKey(for: file), replacing: expected) { _ in
                        try Data("another item".utf8).write(to: file, options: .atomic)
                    }
                }
            }
            #expect(try Data(contentsOf: file) == Data("another item".utf8))
            try FileManager.default.removeItem(at: file)
        }
        #expect(tree.text("kept") == "kept")
    }

    @Test func publicationAndCleanupLeaveAReplacedTemporaryAlone() throws {
        let tree = try TestTree("state/")
        let storage = context(tree, "state"), file = storage.url(IndexPersistence.cacheName)
        let marker = Data("replacement".utf8)
        var replacement: URL?
        #expect(throws: (any Error).self) {
            try IndexDatabaseFiles.withAccess(to: file, .exclusive) { files in
                try files.replace(key: storage.databaseKey(for: file), replacing: nil) { _ in
                    let name = try #require(TestTree.listing(of: tree.url("state")).first { $0.hasSuffix(".tmp") })
                    let temporary = tree.url("state").appending(path: name)
                    try marker.write(to: temporary, options: .atomic)
                    replacement = temporary
                }
            }
        }
        let kept = try #require(replacement)
        #expect(try Data(contentsOf: kept) == marker)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func aReplacedCacheOrJournalCannotRedirectWritesIntoOtherFiles() throws {
        let tree = try TestTree("state/", "kept")
        let storage = context(tree, "state"), file = storage.url(IndexPersistence.cacheName)
        let store = index(entries: 5)
        func save(_ cursor: UInt64) throws {
            try IndexPersistence.save(store, eventID: cursor, excluded: [], to: file, storage: storage)
        }
        try save(1)
        let snapshot = try Data(contentsOf: file)
        store.write { $0.mtime[1] = 3 }
        for destination in [file.path + "-journal", file.path] {
            if destination == file.path { try FileManager.default.removeItem(at: file) }
            for hardLink in [false, true] {
                if hardLink { try FileManager.default.linkItem(atPath: tree.url("kept").path, toPath: destination) }
                else { try FileManager.default.createSymbolicLink(atPath: destination, withDestinationPath: tree.url("kept").path) }
                #expect(throws: (any Error).self) { try save(2) }
                #expect(tree.text("kept") == "kept")
                try FileManager.default.removeItem(atPath: destination)
            }
        }
        try snapshot.write(to: file)
        try save(2)
        #expect(try IndexPersistence.load(from: file, storage: storage).0.read { $0.mtime[1] } == 3)
    }

    private func rewriteAsPreviousFormat(_ file: URL, version: Int, storage: SecureStorage.Context) throws {
        let database = try IndexDatabase(file: file, key: storage.databaseKey(for: file))
        try database.transaction(writing: true) {
            if version == 9 {
                // The v9 format has the same base blocks and no durable edit tables.
                try database.execute("DROP TABLE edits")
                try database.execute("DROP TABLE edit_budget")
            }
            let query = try database.prepare("SELECT data FROM metadata WHERE id=1")
            let found = try query.next()
            try #require(found)
            var metadata = try #require(JSONSerialization.jsonObject(with: query.data(at: 0)) as? [String: Any])
            metadata["version"] = version
            metadata.removeValue(forKey: "fileDetail")
            let encoded = try JSONSerialization.data(withJSONObject: metadata)
            let update = try database.prepare("UPDATE metadata SET data=? WHERE id=1")
            try encoded.withUnsafeBytes { try update.write(bytes: $0, at: 1) }
        }
    }

    @Test func theCurrentDatabaseRequiresAnExplicitRetentionPolicy() throws {
        let tree = try TestTree("state/")
        let storage = context(tree, "state")
        let file = storage.url(IndexPersistence.cacheName)
        try IndexPersistence.save(index(entries: 5), eventID: 1, excluded: [], to: file, storage: storage)
        try rewriteAsPreviousFormat(file, version: Int(IndexPersistence.version), storage: storage)
        #expect(throws: (any Error).self) { try IndexPersistence.load(from: file, storage: storage) }
    }

    @Test func upgradingReplaysValuesAcrossBlockBoundariesAndRemapsRepairProgress() throws {
        let tree = try TestTree("state/")
        let storage = context(tree, "state")
        let old = storage.url("index-v10.sealed")
        let file = storage.url(IndexPersistence.cacheName)
        let store = index(entries: 12_000)
        try IndexPersistence.save(store, eventID: 1, excluded: [], to: old, storage: storage)
        let retired: [Int32] = [1, 2047, 2048, 4096, 10_000]
        let kept = [2, 2046, 2049, 4095, 4097, 8192, 11_999, 12_000]
        store.write { columns in
            columns.removeChildren(retired, of: 0)
            for i in kept {
                columns.sizes[i].bytes = Int64(i) << 32
                columns.sizes[i].allocated = Int64(i) * 4096
                columns.mtime[i] = UInt32(i * 3)
                columns.fileKey[i] = UInt32(i * 5)
            }
        }
        let repair = IndexRepair(journal: ["one"], nextEntry: 9000)
        try IndexPersistence.save(store, eventID: 2, excluded: [], to: old, storage: storage, repair: repair)
        try rewriteAsPreviousFormat(old, version: 10, storage: storage)
        let original = try Data(contentsOf: old)
        let (imported, header) = try IndexPersistence.loadForStartup(from: file, storage: storage,
                                                                     importingPreviousIndex: true, fileDetail: .searchableFiles)
        #expect(header.repair == IndexRepair(journal: ["one"], nextEntry: 8996))
        #expect(header.eventID == 2)
        #expect(imported.read { $0.count } == 12_001 - retired.count)
        #expect(imported.read { $0.sizes.totals.files.count } == 1)
        #expect(imported.read { $0.sizes.files.bytes.count } == 12_000 - retired.count)
        for i in kept {
            let path = "/project/file-\(i - 1).swift"
            let id = try #require(imported.read { $0.lookup(path) })
            #expect(imported.read { $0.sizes[Int(id)] } == store.read { $0.sizes[i] })
            #expect(imported.read { $0.mtime[Int(id)] } == UInt32(i * 3))
            #expect(imported.read { $0.fileKey[Int(id)] } == UInt32(i * 5))
        }
        #expect(try Data(contentsOf: old) == original)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func cancellingDuringConversionLeavesTheOriginalCheckpointAvailableForRetry() throws {
        let tree = try TestTree("state/")
        let storage = context(tree, "state")
        let old = storage.url("index-v10.sealed")
        let file = storage.url(IndexPersistence.cacheName)
        let store = index(entries: 12_000)
        try IndexPersistence.save(store, eventID: 23, excluded: [], to: old, storage: storage)
        try rewriteAsPreviousFormat(old, version: 10, storage: storage)
        let original = try Data(contentsOf: old)

        func load(stoppingAt stop: Int?) throws -> Int {
            var checks = 0
            let (loaded, header) = try IndexPersistence.loadForStartup(from: file, storage: storage,
                                                                       importingPreviousIndex: true, fileDetail: .searchableFiles) {
                checks += 1
                if checks == stop { throw CancellationError() }
            }
            #expect(loaded.read { $0.count == 12_001 && $0.fileDetail == .searchableFiles })
            #expect(header.eventID == 23)
            return checks
        }

        let checks = try load(stoppingAt: nil)
        for stop in [checks / 4, checks / 2, checks * 3 / 4] {
            #expect(throws: CancellationError.self) { _ = try load(stoppingAt: stop) }
            #expect(!FileManager.default.fileExists(atPath: file.path))
            #expect(try Data(contentsOf: old) == original)
        }
        _ = try load(stoppingAt: nil)
    }

    @Test func anInvalidValueInADiscardedRowStillRejectsTheImport() throws {
        let tree = try TestTree("state/")
        let storage = context(tree, "state")
        let file = storage.url(IndexPersistence.cacheName)
        let store = index(entries: 8192)
        store.write {
            $0.remove(8192)
            $0.sizes[8192].allocated = -1
        }
        try IndexPersistence.save(store, eventID: 8, excluded: [], to: file, storage: storage)
        let original = try Data(contentsOf: file)
        #expect(throws: (any Error).self) {
            try IndexPersistence.loadForStartup(from: file, storage: storage, importingPreviousIndex: false,
                                                fileDetail: .searchableFiles)
        }
        #expect(try Data(contentsOf: file) == original)
    }

    @Test func upgradingV10PacksTheReplayedIndexWithoutReadingTheTreeOrChangingTheOriginal() async throws {
        let tree = try TestTree(".state/", "Library/target/user", "Library/pkg/Cargo.toml",
                                "Library/pkg/target/one", "Library/pkg/target/sub/two", ".cache/three", "kept.swift")
        let fixture = try await IndexWorkerFixture.start(tree, fileDetail: .allFiles, noise: [tree.url("Library").path])
        let storage = fixture.config.storage
        let old = storage.url("index-v10.sealed")
        let current = storage.url(IndexPersistence.cacheName)
        let store = fixture.store
        let target = tree.url("Library/pkg/target").path
        let file = try #require(store.read { $0.lookup(target + "/one") })
        func save(_ cursor: UInt64) throws {
            try IndexPersistence.save(store, eventID: cursor, journal: ["original"], excluded: Array(fixture.config.excluded),
                                      to: old, storage: storage)
        }
        try save(50)
        store.write { $0.setTestAllocation(nil, of: file) }
        try save(77)
        try rewriteAsPreviousFormat(old, version: 10, storage: storage)
        let original = try Data(contentsOf: old)
        let reads = Mutex(0)
        let read: IndexWorker.DirectoryRead = { _, _, _, _, _ in reads.withLock { $0 += 1 }; return EIO }
        let worker = IndexWorker(watchesChanges: false, readDirectory: read, readScannedDirectory: read, mountedVolumes: { _ in [] })
        var config = fixture.config
        config.file = current
        await withCheckedContinuation { done in worker.start(config) { done.resume() } }
        let (loaded, header) = try IndexPersistence.load(from: current, storage: storage)
        #expect(reads.withLock { $0 } == 0)
        #expect(header.eventID == 77 && header.journal == ["original"])
        #expect(try Data(contentsOf: old) == original)
        #expect(loaded.read { $0.count } == store.read { $0.count } - 5)
        #expect(loaded.read { $0.lookup(tree.url("Library/target/user").path) == nil })
        let userFolder = try #require(loaded.read { $0.lookup(tree.url("Library/target").path) })
        #expect(loaded.read { $0.sizes[Int(userFolder)].files == 1 })
        #expect(loaded.read { $0.lookup(tree.url("kept.swift").path) != nil })
        #expect(loaded.read { $0.lookup(target + "/one") == nil && $0.lookup(target + "/sub/two") == nil })
        let folder = try #require(loaded.read { $0.lookup(target) })
        let sub = try #require(loaded.read { $0.lookup(target + "/sub") })
        #expect(loaded.read { $0.allocatedSize(folder) == nil && $0.allocatedSize(sub) != nil })
        #expect(loaded.read { $0.sizes[Int(folder)].files == 2 && $0.sizes[Int(sub)].files == 1 })
        #expect(loaded.read { $0.sizes[0].bytes } == store.read { $0.sizes[0].bytes })
        loaded.write { $0.remove(sub) }
        #expect(loaded.read { $0.allocatedSize(folder) == nil && $0.sizes[Int(folder)].files == 1 })
    }

    @Test func upgradingTheV9DatabasePreservesRowIDsCheckpointAndTheRunningOlderCopy() async throws {
        let tree = try TestTree("state/")
        let storage = context(tree, "state")
        let old = storage.url("index-v9.sealed"), current = storage.url(IndexPersistence.cacheName)
        try IndexPersistence.save(index(entries: 12_000), eventID: 77, journal: ["original"], excluded: [], to: old, storage: storage)
        try rewriteAsPreviousFormat(old, version: 9, storage: storage)
        IndexPersistence.removeSuperseded(in: storage, preservingImport: true)
        let original = try Data(contentsOf: old)
        let worker = IndexWorker(watchesChanges: false)
        let config = IndexConfig(roots: ["/project"], excluded: [], noise: [], file: current, storage: storage)
        await withCheckedContinuation { done in worker.start(config) { done.resume() } }
        let (loaded, header) = try IndexPersistence.load(from: current, storage: storage)
        #expect(header.eventID == 77 && header.journal == ["original"])
        #expect(loaded.read { $0.lookup("/project/file-11999.swift") } == 12_000)
        #expect(try Data(contentsOf: old) == original)
    }

    @Test func anUpgradeSeedsTheDatabaseFromV8AndKeepsTheOriginal() async throws {
        let tree = try TestTree("state/")
        let storage = context(tree, "state"), file = storage.url(IndexPersistence.cacheName)
        let old = storage.url("index-v8.sealed")
        try LegacyIndexWriter.save(index(entries: 10), eventID: 77, journal: ["original"], excluded: [], to: old, storage: storage)
        let bytes = try Data(contentsOf: old)
        let worker = IndexWorker(watchesChanges: false)
        let config = IndexConfig(roots: ["/project"], excluded: [], noise: [], file: file, storage: storage)
        await withCheckedContinuation { done in worker.start(config) { done.resume() } }
        let (loaded, header) = try IndexPersistence.load(from: file, storage: storage)
        #expect(header.eventID == 77 && header.journal == ["original"])
        #expect(loaded.read { $0.lookup("/project/file-3.swift") } == 4)
        #expect(try Data(contentsOf: old) == bytes)
    }
}
