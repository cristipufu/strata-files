import CryptoKit
import Foundation
import Testing
@testable import StrataIndex
import StrataModel

struct ContentIndexDatabaseTests {
    private func context(_ tree: TestTree) -> SecureStorage.Context {
        SecureStorage.Context(directory: tree.url("state"), caches: tree.url("cache"), key: SymmetricKey(size: .bits256))
    }

    private func database(_ storage: SecureStorage.Context, embeddings: Int = 1, sentences: Bool = false) -> ContentIndexDatabase {
        ContentIndexDatabase(directory: storage.directory.appending(path: "semantic"), storage: storage,
                             embeddings: embeddings, sentences: sentences)
    }

    private func read(_ database: ContentIndexDatabase) throws -> (ContentIndexDatabase.Revision, [Int: Data]) {
        var documents: [Int: Data] = [:]
        let revision = try database.load { _ in
            Issue.record("Unexpected fallback to an old snapshot")
        } document: { id, data in
            documents[id] = data
        }
        return (revision, documents)
    }

    @Test func summariesAndBodiesCommitAndRollBackTogether() throws {
        let tree = try TestTree()
        let storage = context(tree)
        let database = database(storage)
        let first = try database.commitDocuments(replacing: .empty) { write in
            for id in 1...4 {
                try write(id, .document(Data([UInt8(id)])))
                try write(id, .summary(Data([UInt8(id + 10)])))
            }
        }
        func check(_ revision: ContentIndexDatabase.Revision, summaries: Set<Int>, bodies: [Int: Data]) throws {
            var cached: [Int: Data] = [:]
            var fallback: [Int: Data] = [:]
            let loaded = try database.load(catalog: { id, entry in
                guard id != 3 else { return false }
                cached[id] = entry
                return true
            }, snapshot: { _ in Issue.record("Unexpected snapshot") }, document: { fallback[$0] = $1 })
            #expect(loaded == revision)
            #expect(cached == Dictionary(uniqueKeysWithValues: summaries.map { ($0, Data([UInt8($0 + 10)])) }))
            #expect(fallback == bodies)
        }
        try check(first, summaries: [1, 2, 4], bodies: [3: Data([3])])
        #expect(throws: ContentIndexDatabase.Failure.invalidIndex) {
            _ = try database.commitDocuments(replacing: first) { write in
                try write(1, .document(Data([9])))
                try write(2, .document(nil))
                try write(1, .summary(Data(repeating: 1, count: 16 * 1024 + 1)))
            }
        }
        try check(first, summaries: [1, 2, 4], bodies: [3: Data([3])])

        // Exercise the SQL used by earlier builds, which cannot know about the catalog.
        let url = storage.directory.appending(path: "semantic").appending(path: ContentIndexDatabase.name)
        let connection = try IndexDatabase(file: url, key: storage.databaseKey(for: url))
        try connection.transaction(writing: true) {
            try connection.execute("UPDATE documents SET body = x'09' WHERE id = 1")
            try connection.execute("DELETE FROM documents WHERE id = 2")
            try connection.execute("INSERT INTO catalog(id, entry) VALUES (9, x'ff')")
        }
        try check(first, summaries: [4], bodies: [1: Data([9]), 3: Data([3])])
        let next = try database.commit(replacing: first) { try $0(9, Data([8])) }
        try check(next, summaries: [4], bodies: [1: Data([9]), 3: Data([3]), 9: Data([8])])
    }

    @Test func selectedRowsRequireTheRankedRevisionAndReleaseStatementsAfterFailure() throws {
        let tree = try TestTree()
        let storage = context(tree)
        let database = database(storage)
        let first = try database.commit(replacing: .empty) { write in
            for id in 1...4 { try write(id, Data([UInt8(id)])) }
        }
        var values: [Int: Data] = [:]
        try database.readDocuments([4, 2], at: first) { values[$0] = $1 }
        #expect(values == [2: Data([2]), 4: Data([4])])
        for bad in [0, -1, 5, Int.max] {
            #expect(throws: ContentIndexDatabase.Failure.invalidIndex) {
                try database.readDocuments([bad], at: first) { _, _ in Issue.record("Read an invalid row") }
            }
        }
        #expect(throws: CancellationError.self) {
            try database.readDocuments([1, 2], at: first) { id, _ in
                #expect(id == 1)
                throw CancellationError()
            }
        }
        let second = try database.commit(replacing: first) { try $0(2, Data([9])) }
        #expect(throws: ContentIndexDatabase.Failure.changed) {
            try database.readDocuments([2], at: first) { _, _ in Issue.record("Read a replacement as an old result") }
        }
        #expect(throws: ContentIndexDatabase.Failure.changed) {
            try self.database(storage, embeddings: 2).readDocuments([2], at: second) { _, _ in Issue.record("Wrong embedding format") }
        }
        try database.readDocuments([2], at: second) { _, data in #expect(data == Data([9])) }
        try database.remove()
        #expect(throws: ContentIndexDatabase.Failure.changed) {
            try database.readDocuments([2], at: second) { _, _ in Issue.record("Revived a deleted row") }
        }
        #expect(try database.size() == 0)
    }

    @Test func aFailedFirstPublicationLeavesNoDatabaseOrTemporary() throws {
        let tree = try TestTree("state/semantic/notes.txt")
        let database = database(context(tree))
        #expect(throws: POSIXError(.ENOSPC)) {
            _ = try database.commit(replacing: .empty) { write in
                try write(1, Data("private title".utf8))
                throw POSIXError(.ENOSPC)
            }
        }
        #expect(try read(database).0 == .empty)
        #expect(tree.snapshot() == ["cache/", "state/", "state/semantic/", "state/semantic/notes.txt"])
    }

    @Test func failurePathsReleaseTheirConnectionsStatementsAndDirectoryLocks() throws {
        let tree = try TestTree()
        let storage = context(tree)
        let database = database(storage)
        let revision = try database.commit(replacing: .empty) { try $0(1, Data("one".utf8)) }
        let directory = tree.url("state/semantic")
        let file = directory.appending(path: ContentIndexDatabase.name)
        let wrongKey = self.database(context(tree))
        for _ in 0..<4 {
            #expect(throws: (any Error).self) { _ = try read(wrongKey) }
            #expect(throws: POSIXError(.ENOSPC)) {
                _ = try database.commit(replacing: revision) { write in
                    try write(1, nil)
                    throw POSIXError(.ENOSPC)
                }
            }
            try IndexDatabaseFiles.withAccess(to: file, .shared) { _ -> Void in
                #expect(throws: CancellationError.self) {
                    try IndexDatabaseFiles.withAccess(to: file, .exclusive, checkCancellation: { throw CancellationError() }) { _ in
                        Issue.record("A cancelled writer entered a read lock")
                    }
                }
            }
        }
        let openFiles = (0..<getdtablesize()).compactMap { TestTree.path(of: $0) }
        #expect(openFiles.filter { $0 == directory.path || $0.hasPrefix(directory.path + "/") }.isEmpty)
        #expect(try read(database).0 == revision)
    }

    @Test func aMissingPayloadIsAnErrorEvenWhenTheContainingDirectoryExists() throws {
        let tree = try TestTree()
        let database = database(context(tree))
        _ = try database.commit(replacing: .empty) { try $0(1, Data("original".utf8)) }
        #expect(throws: POSIXError(.ENOENT)) {
            _ = try database.load(snapshot: { _ in }, document: { _, _ in throw POSIXError(.ENOENT) })
        }
        #expect(try read(database).1 == [1: Data("original".utf8)])
    }

    @Test(arguments: [false, true])
    func aStaleWriterCannotRecreateARemovedDatabase(removeFolder: Bool) throws {
        let tree = try TestTree()
        let database = database(context(tree))
        let revision = try database.commit(replacing: .empty) { try $0(1, Data("one".utf8)) }
        try database.remove()
        if removeFolder { try FileManager.default.removeItem(at: tree.url("state/semantic")) }
        let before = tree.snapshot()
        #expect(throws: ContentIndexDatabase.Failure.changed) {
            _ = try database.commit(replacing: revision) { try $0(2, Data("two".utf8)) }
        }
        #expect(tree.snapshot() == before)
        #expect(try read(database).0 == .empty)
    }

    @Test func invalidPayloadsReserveTheirIDsWithoutReplacingValidNeighbors() throws {
        let tree = try TestTree()
        let storage = context(tree)
        let database = database(storage)
        let revision = try database.commit(replacing: .empty) { try $0(3, Data("three".utf8)) }
        let file = tree.url("state/semantic/index-v4.sealed")
        let connection = try IndexDatabase(file: file, key: storage.databaseKey(for: file))
        try connection.execute("INSERT INTO documents VALUES (1, 'text'), (2, zeroblob(4194305))")
        var invalid: Set<Int> = []
        var valid: [Int: Data] = [:]
        let read = try database.load { _ in Issue.record("Unexpected snapshot") } document: { id, data in
            if let data { valid[id] = data } else { invalid.insert(id) }
        }
        #expect(read == revision)
        #expect(invalid == [1, 2])
        #expect(valid == [3: Data("three".utf8)])
    }

    @Test func aFailedCheckpointRollsBackTheEditsDeletionAndRevisionTogether() throws {
        let tree = try TestTree()
        let storage = context(tree)
        let database = database(storage)
        let old = [1: Data("old".utf8), 2: Data("delete".utf8)]
        let revision = try database.commit(replacing: .empty) { write in
            for (id, value) in old { try write(id, value) }
        }
        #expect(throws: POSIXError(.ENOSPC)) {
            _ = try database.commit(replacing: revision) { write in
                try write(1, Data("edited".utf8))
                try write(2, nil)
                try write(3, Data("new".utf8))
                throw POSIXError(.ENOSPC)
            }
        }
        let reopened = self.database(storage)
        let (afterFailure, recovered) = try read(reopened)
        #expect(afterFailure == revision)
        #expect(recovered == old)
        let updated = try reopened.commit(replacing: revision) { write in
            try write(1, Data("edited".utf8))
            try write(2, nil)
        }
        #expect(updated != revision)
        #expect(try read(database).1 == [1: Data("edited".utf8)])
        #expect(throws: ContentIndexDatabase.Failure.self) {
            _ = try database.commit(replacing: revision) { try $0(2, Data("obsolete".utf8)) }
        }
        #expect(try read(database).0 == updated)
    }

    @Test func interruptedImportAndAReplacedSnapshotNeverPublishPartialOrStaleRows() throws {
        let tree = try TestTree("state/semantic/")
        let storage = context(tree)
        let old = tree.url("state/semantic/index.sealed")
        let original = Data("v3".utf8)
        try storage.write(original, to: old)
        let before = try Data(contentsOf: old)
        let database = database(storage)
        let revision = try database.load { data in
            #expect(data == original)
        } document: { _, _ in Issue.record("Unexpected database") }
        #expect(throws: POSIXError(.ENOSPC)) {
            _ = try database.commit(replacing: revision) { write in
                try write(1, Data("new".utf8))
                throw POSIXError(.ENOSPC)
            }
        }
        #expect(try Data(contentsOf: old) == before)
        #expect(throws: ContentIndexDatabase.Failure.changed) {
            _ = try database.commit(replacing: revision) { write in
                try write(1, original)
                try storage.write(Data("replacement".utf8), to: old)
            }
        }
        #expect(throws: ContentIndexDatabase.Failure.changed) {
            _ = try database.commit(replacing: revision) { _ in
                Issue.record("Started importing a snapshot already replaced on disk")
            }
        }
        #expect(storage.read(old) == Data("replacement".utf8))
        #expect(tree.snapshot() == ["cache/", "state/", "state/semantic/", "state/semantic/index.sealed"])
    }

    @Test func reopeningSweepsOnlyAbandonedPrivateContentDatabases() throws {
        let prefix = "state/semantic/index-v4.sealed."
        let abandoned = prefix + UUID().uuidString + ".tmp"
        let fresh = prefix + UUID().uuidString + ".tmp"
        let earlier = "state/semantic/index.sealed." + UUID().uuidString + ".tmp"
        let note = prefix + "notes.tmp"
        let tree = try TestTree(abandoned, fresh, earlier, note)
        let database = database(context(tree))
        let revision = try database.commit(replacing: .empty) { try $0(1, Data("one".utf8)) }
        for path in [abandoned, earlier, note] {
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: tree.url(path).path)
        }
        let before = tree.snapshot()
        #expect(try read(database).0 == revision)
        #expect(tree.snapshot() == before.filter { $0 != abandoned })
        for path in [fresh, earlier, note] { #expect(tree.text(path) == path) }
    }

    @Test(arguments: [false, true])
    func aDifferentEmbeddingFormatStartsFreshOnlyOnItsFirstCommit(sentenceChange: Bool) throws {
        let tree = try TestTree()
        let storage = context(tree)
        let database = database(storage)
        let revision = try database.commit(replacing: .empty) { try $0(1, Data("old".utf8)) }
        let file = tree.url("state/semantic/index-v4.sealed")
        let before = try Data(contentsOf: file)
        let next = self.database(storage, embeddings: sentenceChange ? 1 : 2, sentences: sentenceChange)
        let (expected, records) = try read(next)
        #expect(records.isEmpty && expected == revision)
        #expect(try Data(contentsOf: file) == before)
        _ = try next.commit(replacing: expected) { try $0(2, Data("compatible".utf8)) }
        #expect(try read(next).1 == [2: Data("compatible".utf8)])
        #expect(try read(database).1.isEmpty)
    }

    @Test func encryptionAndReadFailuresPreserveTheAuthenticatedDatabaseAndNeverExposeAnEarlierSnapshot() throws {
        let tree = try TestTree()
        let storage = context(tree)
        let database = database(storage)
        let secret = Data("private documents and distinctive passage terms".utf8)
        let revision = try database.commit(replacing: .empty) { try $0(1, secret) }
        let file = tree.url("state/semantic/index-v4.sealed")
        var info = stat()
        try #require(lstat(file.path, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o600)
        let bytes = try Data(contentsOf: file)
        #expect(bytes.range(of: secret) == nil)
        #expect(!bytes.starts(with: Data("SQLite format".utf8)))
        let wrongKey = self.database(context(tree))
        #expect(throws: (any Error).self) { _ = try read(wrongKey) }
        #expect(throws: (any Error).self) {
            _ = try wrongKey.commit(replacing: revision) { try $0(1, nil) }
        }
        #expect(try Data(contentsOf: file) == bytes)
        #expect(try read(database).1 == [1: secret])

        let previous = tree.url("state/semantic/index.sealed")
        try storage.write(Data("old snapshot".utf8), to: previous)
        let truncated = Data(bytes.prefix(80))
        try truncated.write(to: file)
        #expect(throws: (any Error).self) { _ = try read(database) }
        #expect(try Data(contentsOf: file) == truncated)
        #expect(storage.read(previous) == Data("old snapshot".utf8))
    }
}
