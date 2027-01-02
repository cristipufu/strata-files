import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import StrataAI
@testable import StrataIndex
import StrataModel

struct SemanticCheckpointTests {
    private func configuration(_ tree: TestTree) -> SemanticIndex.Configuration {
        let storage = SecureStorage.Context(directory: tree.url("state"), caches: tree.url("cache"),
                                            key: SymmetricKey(size: .bits256))
        var configuration = SemanticIndex.Configuration(roots: [tree.url("documents")], storage: storage)
        configuration.throttle = .zero
        return configuration
    }

    private func index(_ configuration: SemanticIndex.Configuration, storage: (any SemanticStorage)? = nil,
                       waitForIdle: @escaping @Sendable () async -> Void = SemanticIndex.waitForSearchIdle) -> SemanticIndex {
        let embedder = Embedder(label: "strata.tests.checkpoints", qos: .utility, sentences: false) { text, _ in
            var vector = Array(repeating: Float(0), count: Embedder.wordDimension)
            vector[text.contains("cobalt") ? 1 : 0] = 1
            return PassageEmbedding(word: vector)
        }
        let instant = ContinuousClock.now
        return SemanticIndex(configuration: configuration, storage: storage ?? SemanticDocumentStore(configuration: configuration),
                             indexEmbedder: embedder, queryEmbedder: embedder, now: { instant }, waitForIdle: waitForIdle)
    }

    private nonisolated final class ControlledStore: SemanticStorage {
        enum Pause { case none, loaded, passages, beforeExcerpts, excerpts, saving, saved }
        private let store: SemanticDocumentStore
        private let pause: Pause
        private let failsFirst: Bool
        private let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let batches = Mutex<[Set<String>]>([])
        let loads = Mutex(0)
        let passageReads = Mutex(0)
        let selections = Mutex<[[String]]>([])
        let excerpts = Mutex<[[String]]>([])
        let readExcerpts = HeldProgress<Void, Void>()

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

        func load(_ detail: SemanticDetail) throws -> SemanticLibrary {
            let result = try store.load(detail)
            let first = loads.withLock { $0 += 1; return $0 == 1 }
            if first && pause == .loaded { try hold() }
            if case .selected(let paths, _) = detail {
                selections.withLock { $0.append(paths.values.sorted()) }
            }
            if detail != .catalog {
                let firstSearch = passageReads.withLock { $0 += 1; return $0 == 1 }
                if firstSearch && pause == .passages { try hold() }
                if pause == .saved && !batches.withLock({ $0.isEmpty }) { started.signal() }
            }
            return result
        }

        func passages(_ requests: [Int: SemanticPassage.Request],
                      at revision: ContentIndexDatabase.Revision) async throws -> [String: SemanticPassage] {
            let first = excerpts.withLock { $0.append(requests.values.map(\.path)); return $0.count == 1 }
            if first && pause == .beforeExcerpts { await readExcerpts.read { _ in } }
            defer { if pause == .saved { started.signal() } }
            let passages = try await store.passages(requests, at: revision)
            if first && pause == .excerpts { await readExcerpts.read { _ in } }
            return passages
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

    @Test func onlyRankedWinnersReadTextAndUncommittedEditsKeepTheirOwnText() async throws {
        let tree = try TestTree((0..<40).map { "documents/quartz-\($0).txt" })
        let config = configuration(tree)
        try await index(config).update()
        let store = ControlledStore(config)
        let index = index(config, storage: store)
        #expect(await index.explain("quartz").count == 40)
        #expect(store.excerpts.withLock { $0.isEmpty })
        let hits = await index.search("quartz", limit: 3)
        #expect(hits.count == 3)
        #expect(hits.allSatisfy { $0.snippet.contains("quartz") })
        #expect(store.excerpts.withLock { $0.map { $0.sorted() } } == [hits.map(\.url.path).sorted()])
        let edit = tree.url("documents/quartz-1.txt")
        try Data("cobalt replacement for quartz".utf8).write(to: edit)
        await index.refresh(edit)
        let local = await index.search("cobalt", limit: 1)
        #expect(local.first?.url == edit.lexicallyStandardized && local.first?.snippet.contains("replacement") == true)
        #expect(store.excerpts.withLock { $0.count } == 1)
        #expect(await index.save())
        #expect(await index.search("cobalt", limit: 1).first?.snippet.contains("replacement") == true)
        #expect(store.excerpts.withLock { $0.last } == [edit.lexicallyStandardized.path])
        #expect(await index.search("quartz", limit: 40).count == 40)
        #expect(store.excerpts.withLock { $0.suffix(2).map(\.count) } == [32, 8])
    }

    @Test func memoryPressureWaitsForTheLastQueryAndReleasesItsSearchRows() async throws {
        let tree = try TestTree("documents/quartz.txt")
        let config = configuration(tree)
        try await index(config).update()
        let store = ControlledStore(config, pause: .excerpts)
        let index = index(config, storage: store)
        let first = Task { await index.search("quartz") }
        await store.readExcerpts.started(1)
        await index.releaseSearchCache()
        #expect(await index.search("quartz").count == 1)
        #expect(await index.vectorStorageBytes.word > 0)
        await store.readExcerpts.finish(0, with: ())
        #expect(await first.value.first?.snippet.contains("quartz") == true)
        #expect(await index.indexedFileCount == 1)
        #expect(await index.vectorStorageBytes.word == 0)
        #expect(await index.search("quartz").count == 1)
        #expect(store.passageReads.withLock { $0 } == 2)
        await index.releaseSearchCache()
        #expect(await index.vectorStorageBytes.word == 0)
    }

    enum Interruption { case replace, forget, disable, reset, cancel }

    @Test(arguments: [Interruption.replace, .forget, .disable, .reset, .cancel])
    func aLateExcerptCannotPublishAfterAnInterruption(_ interruption: Interruption) async throws {
        let tree = try TestTree("documents/quartz.txt")
        let config = configuration(tree)
        try await index(config).update()
        let store = ControlledStore(config, pause: .excerpts)
        let index = index(config, storage: store)
        let file = tree.url("documents/quartz.txt")
        let search = Task { await index.search("quartz") }
        await store.readExcerpts.started(1)
        switch interruption {
        case .replace:
            try Data("cobalt replacement".utf8).write(to: file)
            await index.refreshAndSave([file])
        case .forget: await index.forget(file)
        case .disable: _ = index.scope.configure(enabled: false, roots: config.roots, excluding: [])
        case .reset: #expect(await index.reset())
        case .cancel: search.cancel()
        }
        await store.readExcerpts.finish(0, with: ())
        #expect(await search.value.isEmpty)
        switch interruption {
        case .replace: #expect(await index.search("cobalt").first?.snippet.contains("replacement") == true)
        case .cancel: #expect(await index.search("quartz").count == 1)
        default: #expect(await index.search("quartz").isEmpty)
        }
    }

    @Test func releasingSearchRowsKeepsUnsavedEditsAndDeletionsThroughAFailedCheckpoint() async throws {
        let tree = try TestTree((0..<24).map { "documents/quartz-\($0).txt" })
        let config = configuration(tree)
        try await index(config).update()
        let store = ControlledStore(config, failsFirst: true)
        let index = index(config, storage: store)
        #expect(await index.explain("quartz").count == 24)
        let before = await index.vectorStorageBytes.word
        let changed = tree.url("documents/quartz-0.txt")
        try Data("cobalt replacement text".utf8).write(to: changed)
        await index.refresh(changed)
        await index.forget(tree.url("documents/quartz-1.txt"))
        await index.releaseSearchCache()
        let retained = await index.vectorStorageBytes.word
        #expect(retained > 0 && retained < before)
        #expect(await index.indexedFileCount == 23)
        #expect(await index.save() == false)
        #expect(await index.search("cobalt").first?.snippet.contains("replacement") == true)
        #expect(await index.explain("quartz").count == 23)
        #expect(await index.save())
        await index.releaseSearchCache()
        #expect(await index.vectorStorageBytes.word == 0)
        let fresh = self.index(config)
        #expect(await fresh.search("cobalt").first?.url.lastPathComponent == "quartz-0.txt")
        #expect(await fresh.explain("quartz").count == 23)
    }

    @Test func aLocalDeletionDuringAnExcerptReadPreservesTheOtherHits() async throws {
        let tree = try TestTree("documents/quartz-1.txt", "documents/quartz-2.txt")
        let config = configuration(tree)
        try await index(config).update()
        let store = ControlledStore(config, pause: .beforeExcerpts)
        let index = index(config, storage: store)
        let search = Task { await index.search("quartz") }
        await store.readExcerpts.started(1)
        await index.forget(tree.url("documents/quartz-1.txt"))
        #expect(await index.save())
        await store.readExcerpts.finish(0, with: ())
        #expect(await search.value.map(\.url.lastPathComponent) == ["quartz-2.txt"])
        #expect(store.excerpts.withLock { $0.map(\.count) } == [2, 1])
    }

    @Test(arguments: [false, true])
    func aPublishedCheckpointCanSupplyPassagesBeforeTheSaveReturns(warm: Bool) async throws {
        let tree = try TestTree("documents/quartz.txt", "documents/amber.txt")
        let config = configuration(tree)
        try await index(config).update()
        let store = ControlledStore(config, pause: .saved)
        defer { store.release.signal() }
        let index = index(config, storage: store)
        try await index.update()
        if warm { #expect(await index.explain("quartz").count == 2) }
        let changed = tree.url("documents/amber.txt")
        try Data("cobalt replacement text".utf8).write(to: changed)
        await index.refresh(changed)
        let saving = Task { await index.save() }
        try await store.waitUntilPaused()
        let search = Task { await index.search("quartz", limit: 1) }
        try await store.waitUntilPaused()
        store.release.signal()
        #expect(await saving.value)
        #expect(await search.value.first?.url.lastPathComponent == "quartz.txt")
        #expect(await index.search("cobalt").first?.snippet.contains("replacement") == true)
    }

    @Test func aReplacedDatabaseCannotSupplyTextForOldRankingRows() async throws {
        let tree = try TestTree("documents/quartz.txt")
        let config = configuration(tree)
        let writer = index(config)
        try await writer.update()
        let reader = index(config)
        #expect(await reader.explain("quartz").count == 1)
        let url = tree.url("documents/quartz.txt")
        try Data("cobalt in the new revision".utf8).write(to: url)
        await writer.refreshAndSave([url])
        #expect(await reader.search("quartz").isEmpty)
        #expect(await reader.search("cobalt").first?.snippet.contains("new revision") == true)
        #expect(await reader.indexedFileCount == 1)
    }

    @Test func aMissingOrDamagedCatalogRebuildsOnTheNextEditWithoutRewritingOtherDocuments() async throws {
        let tree = try TestTree("documents/quartz.txt", "documents/amber.txt", "documents/stone.txt")
        let config = configuration(tree)
        let database = ContentIndexDatabase(directory: config.storeDirectory, storage: config.storage,
                                            embeddings: Embedder.revision, sentences: false)
        let file = config.storeDirectory.appending(path: ContentIndexDatabase.name)
        try await index(config).update()
        func summaryCount() throws -> Int {
            var summaries = 0
            _ = try database.load(catalog: { _, _ in summaries += 1; return true }, snapshot: { _ in
                Issue.record("Unexpected snapshot")
            }, document: { _, _ in })
            return summaries
        }
        func documents() throws -> [Int: Data] {
            var documents: [Int: Data] = [:]
            _ = try database.load(snapshot: { _ in Issue.record("Unexpected snapshot") },
                                  document: { documents[$0] = $1 })
            return documents
        }
        #expect(try summaryCount() == 3)
        let before = try documents()
        let connection = try IndexDatabase(file: file, key: config.storage.databaseKey(for: file))
        try connection.execute("DELETE FROM catalog WHERE id = 1")
        try connection.execute("UPDATE catalog SET entry = x'00' WHERE id = 2")
        let bytes = try Data(contentsOf: file)
        let reopened = index(config)
        try await reopened.update()
        #expect(await reopened.indexedFileCount == 3)
        #expect(await reopened.vectorStorageBytes.word == 0)
        #expect(try Data(contentsOf: file) == bytes)
        let edited = tree.url("documents/quartz.txt")
        try Data("cobalt replacement text".utf8).write(to: edited)
        await reopened.refreshAndSave([edited])
        #expect(try summaryCount() == 3)
        let after = try documents()
        #expect(before.keys.filter { after[$0] == before[$0] }.count == 2)
        let fresh = index(config)
        try await fresh.update()
        #expect(await fresh.indexedFileCount == 3)
        #expect(await fresh.vectorStorageBytes.word == 0)
        #expect(await fresh.search("cobalt").first?.snippet.contains("replacement") == true)
    }

    @Test func maintenanceAndUnrelatedQueriesKeepOnlyTheCatalog() async throws {
        let tree = try TestTree("documents/quartz.txt", "documents/empty.txt", "documents/amber.txt")
        try Data().write(to: tree.url("documents/empty.txt"))
        var config = configuration(tree)
        config.maxFiles = 3
        let build = index(config)
        try await build.update()
        #expect(await build.indexedFileCount == 2)
        #expect(await build.vectorStorageBytes.word == 0)

        let store = ControlledStore(config)
        let reopened = index(config, storage: store)
        try await reopened.update()
        #expect(await reopened.indexedFileCount == 2)
        #expect(await reopened.vectorStorageBytes.word == 0)
        #expect(store.batches.withLock { $0.isEmpty })
        #expect(await reopened.search("quartz", in: tree.url("documents-other")).isEmpty)
        #expect(store.passageReads.withLock { $0 } == 0)
        try Data("cobalt".utf8).write(to: tree.url("documents/empty.txt"))
        try await reopened.update()
        #expect(store.batches.withLock { $0 } == [[tree.url("documents/empty.txt").lexicallyStandardized.path]])
        #expect(await reopened.indexedFileCount == 3)
        #expect(await reopened.vectorStorageBytes.word == 0)
        #expect(await reopened.search("cobalt", in: tree.root).first?.url.lastPathComponent == "empty.txt")
        #expect(await reopened.explain("quartz").count == 3)
        #expect(store.passageReads.withLock { $0 } == 1)
    }

    @Test func aScopedSearchReadsJustItsColdDocumentsAndKeepsTheRestInTheCatalog() async throws {
        let tree = try TestTree("documents/a/quartz-one.txt", "documents/ab/quartz-two.txt",
                                "documents/b/quartz-three.txt", "documents/a/empty.txt", "documents/other/")
        try Data().write(to: tree.url("documents/a/empty.txt"))
        let config = configuration(tree)
        try await index(config).update()
        let store = ControlledStore(config)
        let index = index(config, storage: store)
        let first = tree.url("documents/a")
        let third = tree.url("documents/b")

        #expect(await index.search("quartz", in: tree.url("documents/other")).isEmpty)
        #expect(store.passageReads.withLock { $0 } == 0)
        #expect(await index.search("quartz", in: first).map(\.url.lastPathComponent) == ["quartz-one.txt"])
        #expect(await index.search("quartz", in: first).count == 1)
        #expect(await index.search("quartz", in: third).map(\.url.lastPathComponent) == ["quartz-three.txt"])
        let expected = ["a/quartz-one.txt", "b/quartz-three.txt"].map { [tree.url("documents/" + $0).lexicallyStandardized.path] }
        #expect(store.selections.withLock { $0 } == expected)
        #expect(store.passageReads.withLock { $0 } == 2)
        #expect(await index.indexedFileCount == 3)
        await index.releaseSearchCache()
        #expect(await index.vectorStorageBytes.word == 0)
        #expect(await index.search("quartz").count == 3)
        #expect(store.passageReads.withLock { $0 } == 3)
    }

    @Test func aWiderQueryKeepsTheRevisionOfAScopedHitAwaitingItsExcerpt() async throws {
        let tree = try TestTree("documents/a/quartz.txt", "documents/ab/sibling.txt")
        let config = configuration(tree)
        try await index(config).update()
        let store = ControlledStore(config, pause: .beforeExcerpts)
        let index = index(config, storage: store)
        let folder = tree.url("documents/a")
        let scoped = Task { await index.search("quartz", in: folder) }
        await store.readExcerpts.started(1)
        #expect(await index.explain("quartz").count == 2)
        await store.readExcerpts.finish(0, with: ())
        #expect(await scoped.value.first?.snippet.contains("quartz") == true)
        #expect(store.selections.withLock { $0.count } == 1)
        #expect(store.passageReads.withLock { $0 } == 2)
    }

    @Test func aScopedReadSkipsLocalEditsAndDeletionsCommittedWhileReading() async throws {
        let tree = try TestTree("documents/a/old.txt", "documents/a/quartz.txt", "documents/b/other.txt")
        let config = configuration(tree)
        try await index(config).update()
        let store = ControlledStore(config, pause: .passages)
        defer { store.release.signal() }
        let index = index(config, storage: store)
        let folder = tree.url("documents/a")
        let scoped = Task { await index.search("cobalt", in: folder) }
        try await store.waitUntilPaused()
        let changed = tree.url("documents/a/old.txt")
        try Data("cobalt replacement text".utf8).write(to: changed)
        await index.refresh(changed)
        await index.forget(tree.url("documents/a/quartz.txt"))
        #expect(await index.save())
        store.release.signal()
        #expect(await scoped.value.first?.snippet.contains("replacement") == true)
        #expect(await index.explain("cobalt").count == 2)
        #expect(await index.indexedFileCount == 2)
        #expect(store.selections.withLock { $0.count } == 1)
    }

    @Test func aScopedReadOfAReplacedCatalogReopensTheCurrentRevisionOnce() async throws {
        let tree = try TestTree("documents/a/quartz.txt", "documents/b/other.txt")
        let config = configuration(tree)
        let writer = index(config)
        try await writer.update()
        let store = ControlledStore(config)
        let reader = index(config, storage: store)
        try await reader.update()
        let changed = tree.url("documents/a/quartz.txt")
        try Data("cobalt replacement text".utf8).write(to: changed)
        await writer.refreshAndSave([changed])
        #expect(await reader.search("cobalt", in: tree.url("documents/a")).first?.snippet.contains("replacement") == true)
        #expect(store.loads.withLock { $0 } == 2)
        #expect(await reader.indexedFileCount == 2)
    }

    @Test func searchesSharePassagesUntilIdleAndANewQueryCancelsRelease() async throws {
        let tree = try TestTree("documents/quartz.txt")
        let config = configuration(tree)
        let store = ControlledStore(config)
        let idle = HeldProgress<Void, Void>()
        let index = index(config, storage: store) { await idle.read { _ in } }
        try await index.update()
        #expect(await index.search("quartz").count == 1)
        await idle.started(1)
        #expect(await index.explain("quartz").count == 1)
        await idle.started(2)
        await idle.finish(0, with: ())
        #expect(await index.vectorStorageBytes.word > 0)
        #expect(store.passageReads.withLock { $0 } == 1)
        await idle.finish(1, with: ())
        for _ in 0..<10_000 {
            if await index.vectorStorageBytes.word == 0 { break }
            await Task.yield()
        }
        try #require(await index.vectorStorageBytes.word == 0)
        #expect(await index.indexedFileCount == 1)
        #expect(await index.search("quartz").count == 1)
        await idle.started(3)
        await idle.finish(2, with: ())
        #expect(store.passageReads.withLock { $0 } == 2)
    }

    @Test(arguments: [true, false])
    func aPassageReadNeverOverwritesNewerEditsAndDeletions(commit: Bool) async throws {
        let tree = try TestTree("documents/amber.txt", "documents/gone.txt", "documents/steady.txt")
        let config = configuration(tree)
        try await index(config).update()
        let store = ControlledStore(config, pause: .passages, failsFirst: !commit)
        defer { store.release.signal() }
        let index = index(config, storage: store)
        try await index.update()
        let search = Task { await index.search("cobalt") }
        try await store.waitUntilPaused()
        let replacing = tree.url("documents/amber.txt")
        try Data("cobalt".utf8).write(to: replacing)
        await index.refresh(replacing)
        await index.forget(tree.url("documents/gone.txt"))
        #expect(await index.save() == commit)
        store.release.signal()
        #expect(await search.value.first?.snippet.contains("cobalt") == true)
        #expect(await index.explain("amber").map(\.url.lastPathComponent).sorted() == ["amber.txt", "steady.txt"])
        #expect(await index.save())
        let reopened = self.index(config)
        #expect(await reopened.search("cobalt").first?.url == replacing.lexicallyStandardized)
        #expect(await reopened.indexedFileCount == 2)
        #expect(tree.text("documents/gone.txt") == "documents/gone.txt")
    }

    @Test func cachedNameAndTitleWordsFollowEditsAndSurviveCacheRelease() async throws {
        let tree = try TestTree("documents/Comets.md")
        let path = tree.url("documents/Comets.md")
        try Data("# Café\nMoonstone".utf8).write(to: path)
        let config = configuration(tree)
        try await index(config).update()
        let reader = index(config)
        #expect(await reader.explain("comet cafe").first?.name == 1)
        #expect(await reader.explain("documents md").first?.name == 0)
        try Data("# Aurora\nChanging sky".utf8).write(to: path)
        await reader.refresh(path)
        #expect(await reader.explain("comet cafe").first?.name == 0.5)
        #expect(await reader.explain("aurora").first?.name == 1)
        #expect(await reader.save())
        await reader.releaseSearchCache()
        #expect(await reader.explain("comet aurora").first?.name == 1)
        #expect(await reader.explain("cafe").first?.name == 0)
    }

    @Test(arguments: [true, false], [true, false])
    func aLatePassageReadCannotReviveAResetOrCancelledSearch(reset: Bool, scoped: Bool) async throws {
        let tree = try TestTree("documents/a/quartz.txt")
        if scoped { try tree.add(["documents/ab/cobalt.txt"]) }
        let folder = scoped ? tree.url("documents/a") : nil
        let config = configuration(tree)
        try await index(config).update()
        let store = ControlledStore(config, pause: .passages)
        defer { store.release.signal() }
        let index = index(config, storage: store)
        try await index.update()
        let search = Task { await index.search("quartz", in: folder) }
        try await store.waitUntilPaused()
        #expect(store.selections.withLock { $0.count } == (scoped ? 1 : 0))
        let resetTask = reset ? Task { await index.reset() } : nil
        if !reset { search.cancel() }
        #expect(await search.value.isEmpty)
        #expect(await index.vectorStorageBytes.word == 0)
        if !reset {
            #expect(await index.search("quartz", in: folder).count == 1)
            #expect(store.passageReads.withLock { $0 } == 2)
        }
        store.release.signal()
        if let resetTask { #expect(await resetTask.value) }
        let saved = scoped ? 2 : 1
        #expect(await index.indexedFileCount == (reset ? 0 : saved))
        #expect(await index.search("quartz", in: folder).count == (reset ? 0 : 1))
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
