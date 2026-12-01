import CryptoKit
import Foundation
import Testing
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
        #expect(try save(150) == 16 * 1024)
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
        second.write { $0.size[2] = 33 }
        try IndexPersistence.save(first, eventID: 2, excluded: [], to: file, storage: storage)
        try IndexPersistence.save(second, eventID: 3, excluded: [], to: file, storage: storage)
        let (latest, cursor) = try IndexPersistence.load(from: file, storage: storage)
        #expect(cursor.eventID == 3 && latest.read { $0.mtime[1] == 1 && $0.size[2] == 33 })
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
        let encoded = try database.statement("SELECT data FROM metadata WHERE id = 1") { query in
            let found = try query.next()
            try #require(found)
            return Data(try query.bytes(at: 0))
        }
        var configuration = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        configuration["entries"] = count
        let malformed = try JSONSerialization.data(withJSONObject: configuration)
        try database.statement("UPDATE metadata SET data = ? WHERE id = 1") { statement in
            try malformed.withUnsafeBytes { try statement.write(bytes: $0, at: 1) }
        }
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
        #expect(try Data(contentsOf: file) == damaged)
    }

    @Test func aRebuildCannotPublishOverAnItemThatArrivedDuringItsFirstSave() throws {
        let tree = try TestTree("state/", "kept")
        let storage = context(tree, "state"), file = storage.url(IndexPersistence.cacheName)
        for alreadyExisted in [false, true] {
            if alreadyExisted { try Data("unreadable index".utf8).write(to: file) }
            let expected = FileIdentity.read(file.path)
            #expect(throws: (any Error).self) {
                try IndexDatabase.replace(at: file, key: storage.databaseKey(for: file), replacing: expected) { _ in
                    try Data("another item".utf8).write(to: file, options: .atomic)
                }
            }
            #expect(try Data(contentsOf: file) == Data("another item".utf8))
            try FileManager.default.removeItem(at: file)
        }
        #expect(tree.text("kept") == "kept")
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
