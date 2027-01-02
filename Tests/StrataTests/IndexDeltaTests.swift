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
                try withUnsafeBytes(of: &value) { bytes in
                    try batch.append(field: 8, part: 0, offset: 0, bytes: bytes)
                    try batch.append(field: 9, part: 0, offset: 0, bytes: bytes)
                }
                try log.append(batch, checkCancellation: {})
            }
        }
        let before = try fixture.scalar("SELECT count(*) FROM edits")
        let observer = try IndexDatabase(file: fixture.file, key: fixture.storage.databaseKey(for: fixture.file))
        #expect(throws: CancellationError.self) {
            try log.makeRoom(for: nil) {
                let query = try observer.prepare("SELECT count(*) FROM edits")
                if try query.next(), try query.integer(at: 0) < before { throw CancellationError() }
            }
        }
        let remaining = try fixture.scalar("SELECT count(*) FROM edits")
        #expect(before - remaining == 256)
        #expect(try fixture.savedStamp() == 400)

        try fixture.database.execute("CREATE TRIGGER stop_delete BEFORE DELETE ON edits BEGIN SELECT RAISE(ABORT,'held'); END")
        #expect(throws: (any Error).self) { try log.makeRoom(for: nil, checkCancellation: {}) }
        #expect(try fixture.scalar("SELECT count(*) FROM edits") == remaining)
        #expect(try fixture.savedStamp() == 400)
        try fixture.database.execute("DROP TRIGGER stop_delete")
        try log.makeRoom(for: nil, checkCancellation: {})
        #expect(try fixture.scalar("SELECT bytes FROM edit_budget") == 0)
        #expect(try fixture.scalar("SELECT count(*) FROM edits") == 0)
        let (reopened, _) = try IndexPersistence.load(from: fixture.file, storage: fixture.storage)
        #expect(reopened.read { $0.mtime[0] == 400 && $0.fileKey[0] == 400 })
    }

    @Test func legacyLookupIsRemovedOnCommitAndSurvivesAFailedUpgrade() throws {
        let fixture = try Fixture()
        let schemaCount = "SELECT count(*) FROM sqlite_schema WHERE type='index' AND name='edits_by_block'"
        #expect(try fixture.scalar(schemaCount) == 0)
        fixture.store.write { $0.sizes[0].bytes = 100 }
        try IndexPersistence.save(fixture.store, eventID: 11, excluded: [], to: fixture.file, storage: fixture.storage)
        try fixture.database.execute("CREATE INDEX edits_by_block ON edits(col, part)")
        let (writer, header) = try IndexPersistence.load(from: fixture.file, storage: fixture.storage)
        #expect(header.eventID == 11)
        #expect(try fixture.scalar(schemaCount) == 1)
        writer.write { $0.mtime[0] = 17 }
        func save() throws {
            try IndexPersistence.save(writer, eventID: 12, excluded: [], to: fixture.file, storage: fixture.storage)
        }
        try fixture.database.execute("CREATE TRIGGER reject_edit BEFORE INSERT ON edits BEGIN SELECT RAISE(ABORT,'held'); END")
        #expect(throws: (any Error).self) { try save() }
        #expect(try fixture.scalar(schemaCount) == 1)
        #expect(try fixture.savedStamp() == 1)

        try fixture.database.execute("DROP TRIGGER reject_edit")
        try save()
        #expect(try fixture.scalar(schemaCount) == 0)
        #expect(try fixture.scalar("SELECT count(*) FROM edits") == 2)
        let (reopened, checkpoint) = try IndexPersistence.load(from: fixture.file, storage: fixture.storage)
        #expect(checkpoint.eventID == 12 && reopened.read { $0.lookup("/project") == 0 && $0.mtime[0] == 17 && $0.sizes[0].bytes == 100 })
        let upgraded = try Data(contentsOf: fixture.file)
        try save()
        #expect(try Data(contentsOf: fixture.file) == upgraded)
    }

    @Test(arguments: [-1, 1])
    func aWrongBudgetRefusesCleanupBeforeRetiringAnyEdits(_ delta: Int) throws {
        let fixture = try Fixture()
        fixture.store.write { $0.mtime[0] = 9 }
        try IndexPersistence.save(fixture.store, eventID: 2, excluded: [], to: fixture.file, storage: fixture.storage)
        let actual = try fixture.scalar("SELECT bytes FROM edit_budget")
        let damaged = actual + delta
        try fixture.database.execute("UPDATE edit_budget SET bytes=\(damaged)")
        let log = IndexDeltaLog(database: fixture.database)
        #expect(throws: IndexDatabase.Failure.self) { try log.makeRoom(for: nil, checkCancellation: {}) }
        #expect(try fixture.scalar("SELECT count(*) FROM edits") == 1)
        try fixture.database.execute("UPDATE edit_budget SET bytes=\(actual)")
        try log.makeRoom(for: nil, checkCancellation: {})
        #expect(try fixture.savedStamp() == 9)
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
