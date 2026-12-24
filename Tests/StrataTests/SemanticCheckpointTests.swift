import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import StrataAI
import StrataIndex
import StrataModel

struct SemanticCheckpointTests {
    private func configuration(_ tree: TestTree) -> SemanticIndex.Configuration {
        let storage = SecureStorage.Context(directory: tree.url("state"), caches: tree.url("cache"),
                                            key: SymmetricKey(size: .bits256))
        var configuration = SemanticIndex.Configuration(roots: [tree.url("documents")], storage: storage)
        configuration.throttle = .zero
        return configuration
    }

    private func index(_ configuration: SemanticIndex.Configuration, storage: (any SemanticStorage)? = nil) -> SemanticIndex {
        let embedder = Embedder(label: "strata.tests.checkpoints", qos: .utility, sentences: false) { text, _ in
            var vector = Array(repeating: Float(0), count: Embedder.wordDimension)
            vector[text.contains("cobalt") ? 1 : 0] = 1
            return PassageEmbedding(word: vector)
        }
        let instant = ContinuousClock.now
        return SemanticIndex(configuration: configuration, storage: storage ?? SemanticDocumentStore(configuration: configuration),
                             indexEmbedder: embedder, queryEmbedder: embedder, now: { instant })
    }

    private nonisolated final class ControlledStore: SemanticStorage {
        enum Pause { case none, loaded, saving, saved }
        private let store: SemanticDocumentStore
        private let pause: Pause
        private let failsFirst: Bool
        private let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let batches = Mutex<[Set<String>]>([])
        let loads = Mutex(0)

        init(_ configuration: SemanticIndex.Configuration, pause: Pause = .none, failsFirst: Bool = false) {
            store = SemanticDocumentStore(configuration: configuration)
            self.pause = pause
            self.failsFirst = failsFirst
        }

        func waitUntilPaused() async throws {
            let arrived = try await TestWork.run { self.started.wait(timeout: .now() + 20) == .success }
            try #require(arrived)
        }

        private func hold() throws {
            started.signal()
            guard release.wait(timeout: .now() + 20) == .success else { throw POSIXError(.ETIMEDOUT) }
        }

        func load() throws -> SemanticLibrary {
            let result = try store.load()
            let first = loads.withLock { $0 += 1; return $0 == 1 }
            if first && pause == .loaded { try hold() }
            return result
        }

        func commit(_ checkpoint: SemanticCheckpoint) throws -> ContentIndexDatabase.Revision {
            let first = batches.withLock { $0.append(checkpoint.paths); return $0.count == 1 }
            if first && pause == .saving { try hold() }
            if first && failsFirst { throw POSIXError(.ENOSPC) }
            let revision = try store.commit(checkpoint)
            if first && pause == .saved { try hold() }
            return revision
        }

        func size() throws -> Int64 { try store.size() }
        func remove() throws { try store.remove() }
    }

    @Test(arguments: [true, false])
    func overlappingSavesKeepTheLatestEditAndDeletionEvenIfTheFirstWriteFails(failure: Bool) async throws {
        let tree = try TestTree("documents/a.txt", "documents/ab.txt", "documents/b.txt")
        let config = configuration(tree)
        try await index(config).update()
        let store = ControlledStore(config, pause: .saving, failsFirst: failure)
        defer { store.release.signal() }
        let index = index(config, storage: store)
        let a = tree.url("documents/a.txt"), b = tree.url("documents/b.txt")
        try Data("amber".utf8).write(to: a)
        await index.refresh(a)
        let first = Task { await index.save() }
        try await store.waitUntilPaused()
        await index.forget(a)
        await index.forget(b)
        try Data("cobalt".utf8).write(to: a)
        await index.refresh(a)
        let second = Task { await index.save() }
        store.release.signal()
        #expect(await first.value == !failure)
        _ = await second.value
        #expect(await index.save())
        let batches = store.batches.withLock { $0 }
        #expect(batches == [[a.lexicallyStandardized.path], [a.lexicallyStandardized.path, b.lexicallyStandardized.path]])

        let reopened = self.index(config)
        let hit = try #require(await reopened.search("cobalt").first)
        #expect(hit.url.lastPathComponent == "a.txt" && hit.snippet.contains("cobalt"))
        #expect(await reopened.explain("cobalt").first { $0.url.lastPathComponent == "a.txt" }?.word == 1)
        #expect(await reopened.indexedFileCount == 2)
        #expect(tree.text("documents/b.txt") == "documents/b.txt")
        #expect(tree.text("documents/ab.txt") == "documents/ab.txt")
    }

    @Test func aReinsertDuringAnOutstandingDeletionKeepsTheSameDocumentIdentity() async throws {
        let tree = try TestTree("documents/a.txt", "documents/ab.txt")
        let config = configuration(tree)
        try await index(config).update()
        let store = ControlledStore(config, pause: .saving)
        defer { store.release.signal() }
        let index = index(config, storage: store)
        let a = tree.url("documents/a.txt")
        await index.forget(a)
        let first = Task { await index.save() }
        try await store.waitUntilPaused()
        try Data("cobalt".utf8).write(to: a)
        await index.refresh(a)
        store.release.signal()
        #expect(await first.value)
        let reopened = self.index(config)
        #expect(await reopened.search("cobalt").first?.url.lastPathComponent == "a.txt")
        #expect(await reopened.indexedFileCount == 2)
        await reopened.forget(a)
        #expect(await reopened.save())
        let last = self.index(config)
        _ = await last.search("")
        #expect(await last.indexedFileCount == 1)
    }

    private func writeLegacySnapshot(_ config: SemanticIndex.Configuration) throws -> URL {
        let root = try #require(config.roots.first)
        let fixture = SemanticFixture.make(passages: 2, sentences: config.sentenceEmbeddings, root: root)
        try FileManager.default.createDirectory(at: config.storeDirectory, withIntermediateDirectories: true)
        let snapshot = config.storeDirectory.appending(path: "index.sealed")
        try config.storage.write(PropertyListEncoder().encode(fixture), to: snapshot)
        return snapshot
    }

    @Test func aLegacySnapshotOverTheFileLimitCanStillBeRebuilt() async throws {
        let tree = try TestTree("documents/current.txt")
        var config = configuration(tree)
        config.maxFiles = 1
        let snapshot = try writeLegacySnapshot(config)
        let previous = try Data(contentsOf: snapshot)
        let index = index(config)
        #expect(await index.search("stratamemoryprobe").isEmpty)
        try await index.update()
        #expect(await self.index(config).explain("current").map(\.url.lastPathComponent) == ["current.txt"])
        #expect(try Data(contentsOf: snapshot) == previous)
    }

    @Test func forgettingATransientDocumentDuringImportCannotBlockTheNextSave() async throws {
        let tree = try TestTree("documents/transient.txt", "documents/after.txt")
        let config = configuration(tree)
        _ = try writeLegacySnapshot(config)
        let store = ControlledStore(config, pause: .saving)
        defer { store.release.signal() }
        let index = index(config, storage: store)
        await index.forget(tree.url("documents/document-0.txt"))
        let importing = Task { await index.save() }
        try await store.waitUntilPaused()
        let transient = tree.url("documents/transient.txt")
        await index.refresh(transient)
        await index.forget(transient)
        await index.refresh(tree.url("documents/after.txt"))
        store.release.signal()
        #expect(await importing.value)
        #expect(await index.save())
        let names = await self.index(config).explain("documents").map(\.url.lastPathComponent).sorted()
        #expect(names == ["after.txt", "document-1.txt"])
        #expect(store.batches.withLock { $0.map(\.count) } == [1, 1])
    }

    @Test func aFailedLoadStaysInMemoryAndTheNextFullPassReconcilesAfterRecovery() async throws {
        let tree = try TestTree("documents/original.txt")
        let config = configuration(tree)
        try await index(config).update()
        let file = config.storeDirectory.appending(path: ContentIndexDatabase.name)
        let original = try Data(contentsOf: file)
        let damaged = Data(original.prefix(64))
        try damaged.write(to: file)
        let next = tree.url("documents/next.txt")
        try Data("cobalt".utf8).write(to: next)
        let index = index(config)
        try await index.update()
        #expect(await index.indexedFileCount == 2)
        #expect(await index.search("cobalt").first?.url == next.lexicallyStandardized)
        #expect(await index.save() == false)
        #expect(try Data(contentsOf: file) == damaged)
        try original.write(to: file)
        try FileManager.default.removeItem(at: tree.url("documents/original.txt"))
        try await index.update()
        #expect(await index.save())
        let names = await self.index(config).explain("documents").map(\.url.lastPathComponent)
        #expect(names == ["next.txt"])
    }

    @Test func aStaleWriterCannotUndoAnotherWritersDeletion() async throws {
        let tree = try TestTree("documents/gone.txt", "documents/edited.txt")
        let config = configuration(tree)
        let stale = index(config)
        try await stale.update()
        let winner = index(config)
        try FileManager.default.removeItem(at: tree.url("documents/gone.txt"))
        try await winner.update()
        let edited = tree.url("documents/edited.txt")
        try Data("cobalt".utf8).write(to: edited)
        await stale.refresh(edited)
        #expect(await stale.save() == false)
        _ = await stale.search("")
        #expect(await stale.indexedFileCount == 1)
        let reopened = index(config)
        _ = await reopened.search("")
        #expect(await reopened.indexedFileCount == 1)
        try await stale.update()
        let reconciled = index(config)
        #expect(await reconciled.search("cobalt").first?.snippet.contains("cobalt") == true)
        #expect(await reconciled.indexedFileCount == 1)
    }

    @Test func resetWaitsForPublicationAndIgnoresTheSaveThatHasJustCommitted() async throws {
        let tree = try TestTree("documents/quartz.txt")
        let config = configuration(tree)
        let store = ControlledStore(config, pause: .saved)
        defer { store.release.signal() }
        let index = index(config, storage: store)
        await index.refresh(tree.url("documents/quartz.txt"))
        let saving = Task { await index.save() }
        try await store.waitUntilPaused()
        let reset = Task { await index.reset() }
        for _ in 0..<10_000 {
            if await index.indexedFileCount == 0 { break }
            await Task.yield()
        }
        try #require(await index.indexedFileCount == 0)
        store.release.signal()
        #expect(await reset.value)
        #expect(await saving.value == false)
        #expect(await index.storeSize() == 0)
        #expect(await self.index(config).search("quartz").isEmpty)
        try await index.update()
        #expect(await self.index(config).search("quartz").count == 1)
    }

    @Test func concurrentReadersShareOneLoadAndReleaseTheOwner() async throws {
        let tree = try TestTree("documents/quartz.txt")
        let config = configuration(tree)
        try await index(config).update()
        weak var owner: SemanticIndex?
        weak var backend: ControlledStore?
        do {
            let store = ControlledStore(config, pause: .loaded)
            defer { store.release.signal() }
            let index = index(config, storage: store)
            owner = index
            backend = store
            let first = Task { await index.search("quartz") }
            try await store.waitUntilPaused()
            let second = Task { await index.search("quartz") }
            store.release.signal()
            #expect(await first.value.count == 1)
            #expect(await second.value.count == 1)
            #expect(store.loads.withLock { $0 } == 1)
            await index.forget(tree.url("documents/quartz.txt"))
            #expect(await index.save())
        }
        #expect(owner == nil && backend == nil)
    }

    @Test func aCancelledLoadReleasesTheReaderBeforeStorageReturns() async throws {
        let tree = try TestTree("documents/quartz.txt")
        let config = configuration(tree)
        try await index(config).update()
        let store = ControlledStore(config, pause: .loaded)
        defer { store.release.signal() }
        let index = index(config, storage: store)
        let returned = DispatchSemaphore(value: 0)
        let first = Task {
            let result = await index.search("quartz")
            returned.signal()
            return result
        }
        try await store.waitUntilPaused()
        first.cancel()
        #expect(try await TestWork.run { returned.wait(timeout: .now() + 10) == .success })
        #expect(await first.value.isEmpty)
        #expect(await index.indexedFileCount == 0)
        #expect(await index.search("quartz").count == 1)
        #expect(store.loads.withLock { $0 } == 2)
        await index.forget(tree.url("documents/quartz.txt"))
        store.release.signal()
        #expect(await index.save())
        #expect(await self.index(config).search("quartz").isEmpty)
    }

    @Test func resettingWhileLoadingDoesNotPublishTheLateResult() async throws {
        let tree = try TestTree("documents/quartz.txt")
        let config = configuration(tree)
        try await index(config).update()
        let store = ControlledStore(config, pause: .loaded)
        defer { store.release.signal() }
        let index = index(config, storage: store)
        let returned = DispatchSemaphore(value: 0)
        let search = Task {
            let result = await index.search("quartz")
            returned.signal()
            return result
        }
        try await store.waitUntilPaused()
        let clearing = Task { await index.reset() }
        #expect(try await TestWork.run { returned.wait(timeout: .now() + 10) == .success })
        store.release.signal()
        #expect(await search.value.isEmpty)
        #expect(await clearing.value)
        #expect(await index.indexedFileCount == 0)
        #expect(await index.storeSize() == 0)
        #expect(await self.index(config).search("quartz").isEmpty)
    }

    @Test func unchangedScansDoNotCommitAndAChangedDocumentLeavesTheOthersAlone() async throws {
        let tree = try TestTree((0..<540).map { "documents/doc-\($0).txt" })
        let config = configuration(tree)
        let store = ControlledStore(config)
        let index = index(config, storage: store)
        try await index.update()
        let first = store.batches.withLock { $0 }
        #expect(first.map(\.count) == [512, 28])
        #expect(first.reduce(into: Set<String>()) { $0.formUnion($1) }.count == 540)
        try await index.update()
        #expect(store.batches.withLock { $0 } == first)
        let changed = tree.url("documents/doc-101.txt")
        try Data("a longer cobalt document".utf8).write(to: changed)
        try await index.update()
        #expect(store.batches.withLock { $0 } == first + [[changed.lexicallyStandardized.path]])
        let reopened = self.index(config)
        #expect(await reopened.search("cobalt").first?.url.lastPathComponent == "doc-101.txt")
        #expect(await reopened.indexedFileCount == 540)
    }

    @Test func aFullIndexAlwaysHasRoomForTheNextBatchAfterAnInterruption() throws {
        let tree = try TestTree("documents/")
        var config = configuration(tree)
        config.maxFiles = 520
        let store = SemanticDocumentStore(configuration: config)
        var library = try store.load()
        let record = IndexedFile.Pending(stamp: FileStamp(size: 0, modified: 10), title: nil, chunks: [])
        func path(_ group: String, _ i: Int) -> String {
            tree.url("documents/\(group)-\(i).txt").lexicallyStandardized.path
        }
        func flushOneBatch() throws {
            let checkpoint = try library.takeCheckpoint()
            library.committed(checkpoint, as: try store.commit(checkpoint))
        }
        for i in 0..<config.maxFiles { library.store(record, at: path("old", i)) }
        while library.hasChanges { try flushOneBatch() }
        for i in 0..<config.maxFiles {
            library.remove(path("old", i))
            library.store(record, at: path("new", i))
        }
        try flushOneBatch()
        let midway = try store.load()
        #expect(midway.corpus.files.count == 8)
        while library.hasChanges { try flushOneBatch() }
        let final = try store.load()
        #expect(Set(final.corpus.files.keys) == Set((0..<config.maxFiles).map { path("new", $0) }))
    }

    @Test(arguments: ["malformed", "tooManyChunks", "invalidCounts", "nonfiniteDate", "nonfiniteWord", "invalidPath"])
    func damagedRowsKeepTheirNeighborsAndCanBeRepairedAtCapacity(damage: String) async throws {
        let tree = try TestTree("documents/document-0.txt", "documents/document-1.txt")
        var config = configuration(tree)
        config.maxFiles = 2
        config.maxChunksPerFile = 1
        let database = ContentIndexDatabase(directory: config.storeDirectory, storage: config.storage,
                                            embeddings: Embedder.revision, sentences: false)
        var fixture = SemanticFixture.make(passages: 2, sentences: false, root: tree.url("documents"))
        var damaged = fixture.files[0]
        switch damage {
        case "tooManyChunks": damaged.chunks += damaged.chunks
        case "invalidCounts": damaged.chunks[0].counts = Data()
        case "nonfiniteDate": damaged.modified = .infinity
        case "nonfiniteWord": damaged.chunks[0].word.replaceSubrange(0..<2, with: [0x00, 0x7c])
        case "invalidPath": damaged.path = "/documents/../unrelated"
        default: break
        }
        let encoder = PropertyListEncoder()
        let bad = try damage == "malformed" ? Data([0]) : encoder.encode(damaged)
        let stamp = try #require(SemanticIndex.stamp(tree.url("documents/document-1.txt")))
        fixture.files[1].size = stamp.size
        fixture.files[1].modified = stamp.modified
        let original = try encoder.encode(fixture.files[1])
        _ = try database.commit(replacing: .empty) { write in
            try write(1, bad)
            try write(2, original)
        }
        let file = config.storeDirectory.appending(path: ContentIndexDatabase.name)
        let bytes = try Data(contentsOf: file)
        let index = index(config)
        #expect(await index.search("stratamemoryprobe").first?.url.lastPathComponent == "document-1.txt")
        #expect(await index.indexedFileCount == 1)
        #expect(await index.save())
        #expect(try Data(contentsOf: file) == bytes)
        try await index.update()
        let reopened = self.index(config)
        _ = await reopened.search("")
        #expect(await reopened.indexedFileCount == 2)
        var rows: [Int: Data] = [:]
        _ = try database.load(snapshot: { _ in Issue.record("Unexpected snapshot") }, document: { rows[$0] = $1 })
        #expect(rows.count == 2 && rows[2] == original)
    }
}
