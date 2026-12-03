import CryptoKit
import Foundation
import Testing
@testable import StrataIndex
import StrataModel

struct IndexDeltaTests {
    private struct Fixture {
        let tree: TestTree
        let storage: SecureStorage.Context
        let file: URL
        let store = IndexStore()
        let database: IndexDatabase

        init() throws {
            tree = try TestTree("state/")
            storage = SecureStorage.Context(directory: tree.url("state"), caches: tree.url("state"), key: SymmetricKey(size: .bits256))
            file = storage.url(IndexPersistence.cacheName)
            _ = store.write { $0.addRoot(path: "/project", mtime: 1) }
            try IndexPersistence.save(store, eventID: 1, excluded: [], to: file, storage: storage)
            database = try IndexDatabase(file: file, key: storage.databaseKey(for: file))
        }

        func savedStamp() throws -> UInt32 {
            try IndexPersistence.load(from: file, storage: storage).0.read { $0.mtime[0] }
        }

        func scalar(_ sql: String) throws -> Int {
            let query = try database.prepare(sql)
            let found = try query.next()
            try #require(found)
            return try query.integer(at: 0)
        }
    }

    @Test func foldingRetiresOnlyDurableBatchesAndResumesBetweenBoundedTransactions() throws {
        let fixture = try Fixture()
        let log = IndexDeltaLog(database: fixture.database)
        try fixture.database.transaction(writing: true) {
            for stamp in 1...400 {
                var value = UInt32(stamp).littleEndian, batch = IndexDeltaBatch()
                try withUnsafeBytes(of: &value) { try batch.append(field: 8, part: 0, offset: 0, bytes: $0) }
                try log.append(batch, checkCancellation: {})
            }
        }
        let before = try fixture.scalar("SELECT count(*) FROM edits")
        var passes = 0
        #expect(throws: CancellationError.self) {
            try log.makeRoom(for: nil) {
                passes += 1
                if passes == 3 { throw CancellationError() }
            }
        }
        let remaining = try fixture.scalar("SELECT count(*) FROM edits")
        #expect(remaining > 0 && remaining < before)
        #expect(try fixture.savedStamp() == 400)

        try fixture.database.execute("CREATE TRIGGER stop_delete BEFORE DELETE ON edits BEGIN SELECT RAISE(ABORT,'held'); END")
        #expect(throws: (any Error).self) { try log.makeRoom(for: nil, checkCancellation: {}) }
        #expect(try fixture.scalar("SELECT count(*) FROM edits") == remaining)
        #expect(try fixture.savedStamp() == 400)
        try fixture.database.execute("DROP TRIGGER stop_delete")
        try log.makeRoom(for: nil, checkCancellation: {})
        #expect(try fixture.scalar("SELECT bytes FROM edit_budget") == 0)
        #expect(try fixture.scalar("SELECT count(*) FROM edits") == 0)
        #expect(try fixture.savedStamp() == 400)
    }

    @Test(arguments: [
        "UPDATE edits SET col=100",
        "UPDATE edits SET part=-1",
        "UPDATE edits SET data=x'ffff040009000000'",
        "UPDATE edits SET data=x'0000ff7f09000000'",
        "UPDATE edits SET data=x'00000400'",
        "UPDATE edit_budget SET bytes=0",
        "UPDATE edit_budget SET bytes=999999999",
    ])
    func invalidDurableChangesRefuseTheWholeIndex(_ damage: String) throws {
        let fixture = try Fixture()
        fixture.store.write { $0.mtime[0] = 9 }
        try IndexPersistence.save(fixture.store, eventID: 2, excluded: [], to: fixture.file, storage: fixture.storage)
        try fixture.database.execute(damage)
        #expect(throws: (any Error).self) { try fixture.savedStamp() }
    }

    @Test func recentChangesCanExtendANewSnapshotBlockAndOverwriteItsMiddle() throws {
        var patch = IndexBlockPatch()
        let existing = Data([4, 5]), extra = Data([6, 7, 8])
        existing.withUnsafeBytes { patch.append(offset: 1, bytes: $0) }
        extra.withUnsafeBytes { patch.append(offset: 3, bytes: $0) }
        var block = Data([1, 2])
        try IndexBlockPatch.apply(patch.data, to: &block)
        #expect(block == Data([1, 4, 5, 6, 7, 8]))
    }
}
