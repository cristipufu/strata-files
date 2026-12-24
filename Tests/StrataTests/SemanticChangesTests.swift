import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import StrataAI
@testable import StrataModel

/// The content index is saved whole only when what changed since is as large; until then its changes go beside it.
struct SemanticChangesTests {
    private let key = SymmetricKey(size: .bits256)

    private func configuration(_ tree: TestTree, state: String = "state") -> SemanticIndex.Configuration {
        let storage = SecureStorage.Context(directory: tree.url(state), caches: tree.url("cache"), key: key)
        var configuration = SemanticIndex.Configuration(roots: [tree.url("documents")], storage: storage)
        configuration.throttle = .zero
        return configuration
    }

    private func index(_ configuration: SemanticIndex.Configuration,
                       now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) -> SemanticIndex {
        let embedder = Embedder(label: "strata.tests.semantic-changes", qos: .utility, sentences: false) { _, _ in
            PassageEmbedding()
        }
        return SemanticIndex(configuration: configuration, indexEmbedder: embedder, queryEmbedder: embedder, now: now)
    }

    private func documents(_ count: Int) -> [String] { (0..<count).map { "documents/file-\($0).txt" } }

    private func store(_ tree: TestTree, _ name: String) -> URL { tree.url("state/semantic/\(name)") }

    private func stored(_ tree: TestTree) -> [String] { TestTree.listing(of: tree.url("state/semantic")) }

    private func names(_ hits: [SemanticHit]) -> Set<String> { Set(hits.map { $0.url.lastPathComponent }) }

    /// Every document takes 30 seconds, so each is followed by a checkpoint.
    @Test func aLongRebuildSavesEachCheckpointWithoutRewritingTheIndexEachTime() async throws {
        let tree = try TestTree(documents(64))
        let clock = Mutex(ContinuousClock.now)
        let index = index(configuration(tree), now: { clock.withLock { $0 } })
        let saved = store(tree, "index.sealed"), state = tree.url("state"), quit = tree.url("quit")
        let versions = Mutex<Set<Data>>([])
        try await index.update { report in
            guard report.phase == .indexing else { return }
            clock.withLock { $0 += .seconds(30) }
            if let bytes = try? Data(contentsOf: saved) { versions.withLock { _ = $0.insert(bytes) } }
            // What a quit would leave at this moment.
            if report.processed == 40 { try? FileManager.default.copyItem(at: state, to: quit) }
        }
        #expect((1...7).contains(versions.withLock { $0.count }), "The whole index is written only each time it doubles")

        let afterQuit = self.index(configuration(tree, state: "quit"))
        _ = await afterQuit.search("")
        #expect(await afterQuit.indexedFileCount == 40)
        let reopened = self.index(configuration(tree))
        _ = await reopened.search("")
        #expect(await reopened.indexedFileCount == 64)
    }

    @Test func aSmallChangeIsSavedBesideTheIndexAndReadBackWithIt() async throws {
        let tree = try TestTree(documents(12))
        let first = index(configuration(tree))
        try await first.update()
        let whole = try Data(contentsOf: store(tree, "index.sealed"))
        try Data("quartz".utf8).write(to: tree.url("documents/file-1.txt"))
        try FileManager.default.removeItem(at: tree.url("documents/file-2.txt"))
        try await first.update()
        try Data("feldspar".utf8).write(to: tree.url("documents/file-1.txt"))
        await first.refresh(tree.url("documents/file-1.txt"))
        await first.save()
        #expect(try Data(contentsOf: store(tree, "index.sealed")) == whole)
        #expect(stored(tree) == ["index-changes-0.sealed", "index-changes-1.sealed", "index.sealed"])

        let reopened = index(configuration(tree))
        #expect(names(await reopened.search("feldspar")) == ["file-1.txt"])
        #expect(await reopened.search("quartz").isEmpty)
        // Only `file-2` went; `file-10` and `file-11`, whose names begin like the changed one's, stayed.
        #expect(await reopened.indexedFileCount == 11)
        await reopened.save()
        #expect(stored(tree) == ["index-changes-0.sealed", "index-changes-1.sealed", "index.sealed"], "Reading back changes nothing")
        #expect(try Data(contentsOf: store(tree, "index.sealed")) == whole)
    }

    @Test func changesAsLargeAsTheIndexAreFoldedIntoIt() async throws {
        let tree = try TestTree(documents(4))
        let index = index(configuration(tree))
        try await index.update()
        let whole = try Data(contentsOf: store(tree, "index.sealed"))
        try tree.add(["documents/one.txt"])
        try await index.update()
        #expect(stored(tree) == ["index-changes-0.sealed", "index.sealed"])
        try tree.add(["documents/two.txt", "documents/three.txt", "documents/four.txt"])
        try await index.update()
        #expect(stored(tree) == ["index.sealed"])
        #expect(try Data(contentsOf: store(tree, "index.sealed")) != whole)
        let reopened = self.index(configuration(tree))
        _ = await reopened.search("")
        #expect(await reopened.indexedFileCount == 8)
    }

    @Test func manySmallSavesAreFoldedBeforeTheirFilesPileUp() async throws {
        let tree = try TestTree(documents(1010))
        let index = index(configuration(tree))
        try await index.update()
        let whole = try Data(contentsOf: store(tree, "index.sealed"))
        for _ in 0..<1000 {
            await index.refresh(tree.url("documents/file-0.txt"))
            await index.save()
        }
        #expect(stored(tree).count == 1001)
        #expect(try Data(contentsOf: store(tree, "index.sealed")) == whole, "Hours of small saves don't rewrite the index")
        try Data("quartz".utf8).write(to: tree.url("documents/file-1.txt"))
        await index.refresh(tree.url("documents/file-1.txt"))
        await index.save()
        #expect(stored(tree) == ["index.sealed"])
        let reopened = self.index(configuration(tree))
        #expect(names(await reopened.search("quartz")) == ["file-1.txt"])
        #expect(await reopened.indexedFileCount == 1010)
    }

    /// Strata can end after writing the whole index and before removing the changes it now holds.
    @Test func changesOfAnEarlierIndexAreNeverApplied() async throws {
        let tree = try TestTree(documents(4))
        let index = index(configuration(tree))
        try await index.update()
        try Data("quartz".utf8).write(to: tree.url("documents/file-0.txt"))
        try await index.update()
        let changes = store(tree, "index-changes-0.sealed")
        let old = try Data(contentsOf: changes)
        for number in 0..<4 { try Data("feldspar \(number)".utf8).write(to: tree.url("documents/file-\(number).txt")) }
        try await index.update()
        try #require(stored(tree) == ["index.sealed"])
        try old.write(to: changes)

        let reopened = self.index(configuration(tree))
        #expect(await reopened.search("quartz").isEmpty)
        #expect(await reopened.search("feldspar").count == 4)
        await reopened.forget(tree.url("documents/file-3.txt"))
        await reopened.save()
        #expect(stored(tree) == ["index.sealed"])
        let last = self.index(configuration(tree))
        #expect(names(await last.search("feldspar")) == ["file-0.txt", "file-1.txt", "file-2.txt"])
    }

    @Test func changesThatCannotBeReadKeepWhatWasSavedBeforeThem() async throws {
        let tree = try TestTree(documents(12))
        let index = index(configuration(tree))
        try await index.update()
        for (name, word) in [("file-0", "quartz"), ("file-1", "feldspar"), ("file-2", "gneiss")] {
            try Data(word.utf8).write(to: tree.url("documents/\(name).txt"))
            try await index.update()
        }
        let damaged = store(tree, "index-changes-1.sealed")
        try Data(contentsOf: damaged).dropLast().write(to: damaged)

        let reopened = self.index(configuration(tree))
        #expect(names(await reopened.search("quartz")) == ["file-0.txt"])
        #expect(await reopened.search("feldspar").isEmpty)
        #expect(await reopened.search("gneiss").isEmpty)
        #expect(await reopened.indexedFileCount == 12)
        // The next pass reads the lost documents again and leaves no damaged file behind.
        try await reopened.update()
        #expect(stored(tree) == ["index.sealed"])
        let last = self.index(configuration(tree))
        #expect(names(await last.search("feldspar")) == ["file-1.txt"])
        #expect(names(await last.search("gneiss")) == ["file-2.txt"])
    }

    @Test func changesThatCouldNotBeSavedAreSavedNextTime() async throws {
        let tree = try TestTree(documents(12))
        let index = index(configuration(tree))
        try await index.update()
        let changes = store(tree, "index-changes-0.sealed")
        try FileManager.default.createDirectory(at: changes, withIntermediateDirectories: false)
        try Data("quartz".utf8).write(to: tree.url("documents/file-0.txt"))
        await index.refresh(tree.url("documents/file-0.txt"))
        await index.forget(tree.url("documents/file-1.txt"))
        await index.save()
        try FileManager.default.removeItem(at: changes)
        await index.save()
        #expect(stored(tree) == ["index-changes-0.sealed", "index.sealed"])
        let reopened = self.index(configuration(tree))
        #expect(names(await reopened.search("quartz")) == ["file-0.txt"])
        #expect(await reopened.indexedFileCount == 11)
    }
}
