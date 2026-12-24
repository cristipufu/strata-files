import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import StrataAI
import StrataModel

struct EmbedderCancellationTests {
    private nonisolated final class Calculation: Sendable {
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let calls = Mutex<[(String, Bool)]>([])
        let holdCall: Int
        init(holdCall: Int = 1) { self.holdCall = holdCall }
        func run(_ text: String, _ sentences: Bool) -> PassageEmbedding {
            let shouldHold = calls.withLock { calls in
                calls.append((text, sentences))
                return calls.count == holdCall
            }
            if shouldHold {
                started.signal()
                if release.wait(timeout: .now() + 20) != .success { Issue.record("The held embedding was never released") }
            }
            return PassageEmbedding(word: [1], sentence: sentences ? [2] : nil)
        }
        func embedder() -> Embedder {
            Embedder(label: "strata.tests.embeddings", qos: .utility, sentences: true, calculate: run)
        }
        func waitUntilStarted() async throws {
            let status = try await TestWork.run { self.started.wait(timeout: .now() + 20) == .success }
            try #require(status, "The injected calculation must start")
        }
    }

    @Test func cancellingABatchReleasesItsCallerWhileTheNativeCallIsStillHeld() async throws {
        let calculation = Calculation(), embedder = calculation.embedder()
        defer { calculation.release.signal() }
        let returned = DispatchSemaphore(value: 0)
        let task = Task {
            let result = await embedder.embed(["first", "second", "third"])
            returned.signal()
            return result
        }
        try await calculation.waitUntilStarted()
        task.cancel()
        let stopped = try await TestWork.run { returned.wait(timeout: .now() + 20) == .success }
        #expect(stopped, "Cancellation must not wait for a native model call")
        calculation.release.signal()
        #expect(await task.value.isEmpty)
        let next = await embedder.embed(["next"], wordsOnly: true)
        #expect(next.first?.word == [1] && next.first?.sentence == nil)
        #expect(calculation.calls.withLock { $0.map(\.0) } == ["first", "next"])
        #expect(calculation.calls.withLock { $0.map(\.1) } == [true, false])
    }

    @Test func cancellingAQueuedBatchLeavesOtherCallersAndTheirSentenceSettingIntact() async throws {
        let calculation = Calculation(), embedder = calculation.embedder()
        defer { calculation.release.signal() }
        let first = Task { await embedder.embed(["first"], wordsOnly: true) }
        try await calculation.waitUntilStarted()
        let cancelled = Task { await embedder.embed(["cancelled"]) }
        cancelled.cancel()
        #expect(await cancelled.value.isEmpty)
        let following = Task { await embedder.embed(["following"]) }
        calculation.release.signal()
        #expect(await first.value.first?.word == [1])
        #expect(await following.value.first?.sentence == [2])
        #expect(calculation.calls.withLock { $0.map(\.0) } == ["first", "following"])
        #expect(calculation.calls.withLock { $0.map(\.1) } == [false, true])
    }

    @Test func aCancelledRefreshPreservesItsExistingPassagesAndSavedIndex() async throws {
        let tree = try TestTree("store/", "document-0.txt")
        let fixture = SemanticFixture.make(passages: 1, sentences: false, root: tree.root)
        try SemanticFixture.write(fixture, to: tree.url("store"))
        let original = try Data(contentsOf: tree.url("store/index.sealed"))
        var configuration = SemanticIndex.Configuration(roots: [tree.root], storage: .shared)
        configuration.storeDirectory = tree.url("store")
        let calculation = Calculation()
        defer { calculation.release.signal() }
        let index = SemanticIndex(configuration: configuration, indexEmbedder: calculation.embedder())
        _ = await index.search("")
        let returned = DispatchSemaphore(value: 0)
        let url = tree.url("document-0.txt")
        let task = Task { await index.refresh(url); returned.signal() }
        try await calculation.waitUntilStarted()
        task.cancel()
        #expect(try await TestWork.run { returned.wait(timeout: .now() + 20) == .success })
        calculation.release.signal()
        await task.value
        await index.save()
        #expect(await index.indexedFileCount == 1)
        #expect(try Data(contentsOf: tree.url("store/index.sealed")) == original)
        #expect(tree.snapshot() == ["document-0.txt", "store/", "store/index.sealed"])
    }

    @Test func disablingIndexDuringRefreshDiscardsItsResult() async throws {
        let tree = try TestTree("documents/quartz.txt", "store/")
        let roots = [tree.url("documents")]
        var configuration = SemanticIndex.Configuration(roots: roots, storage: .shared)
        configuration.storeDirectory = tree.url("store")
        let calculation = Calculation()
        defer { calculation.release.signal() }
        let index = SemanticIndex(configuration: configuration, indexEmbedder: calculation.embedder())
        let task = Task { await index.refresh(tree.url("documents/quartz.txt")) }
        try await calculation.waitUntilStarted()
        index.scope.configure(enabled: false, roots: roots, excluding: [])
        calculation.release.signal()
        await task.value
        #expect(await index.indexedFileCount == 0)
        await index.save()
        #expect(tree.snapshot() == ["documents/", "documents/quartz.txt", "store/"])
    }

    private func configuration(_ tree: TestTree) -> SemanticIndex.Configuration {
        let storage = SecureStorage.Context(directory: tree.url("store"), caches: tree.url("cache"),
                                            key: SymmetricKey(size: .bits256))
        var config = SemanticIndex.Configuration(roots: [tree.url("documents")], storage: storage)
        config.throttle = .zero
        return config
    }

    @Test func aLaterForgetWinsEvenForAnItemARefreshBatchHasNotReached() async throws {
        let tree = try TestTree("documents/first.txt", "documents/forget.txt", "documents/last.txt")
        let config = configuration(tree)
        let calculation = Calculation()
        defer { calculation.release.signal() }
        let index = SemanticIndex(configuration: config, indexEmbedder: calculation.embedder())
        let first = tree.url("documents/first.txt"), forgotten = tree.url("documents/forget.txt")
        let last = tree.url("documents/last.txt")
        let task = Task { await index.refreshAndSave([first, forgotten, last, first]) }
        try await calculation.waitUntilStarted()
        await index.forget(forgotten)
        calculation.release.signal()
        await task.value
        #expect(calculation.calls.withLock { $0.count } == 2)
        let reopened = SemanticIndex(configuration: config, queryEmbedder: calculation.embedder())
        let names = await reopened.explain("documents").map(\.url.lastPathComponent).sorted()
        #expect(names == ["first.txt", "last.txt"])
        #expect(tree.text("documents/forget.txt") == "documents/forget.txt")
    }

    @Test(arguments: [false, true], [false, true])
    func aLateDocumentCannotUndoResetOrForget(scan: Bool, reset: Bool) async throws {
        let tree = try TestTree("documents/quartz.txt", "store/")
        let url = tree.url("documents/quartz.txt")
        let config = configuration(tree)
        let before = tree.snapshot()
        let calculation = Calculation()
        defer { calculation.release.signal() }
        let index = SemanticIndex(configuration: config, indexEmbedder: calculation.embedder())
        let pending = Task {
            if scan { try await index.update() }
            else { await index.refresh(url) }
        }
        try await calculation.waitUntilStarted()
        if reset { #expect(await index.reset()) }
        else { await index.forget(url) }
        calculation.release.signal()
        do {
            try await pending.value
            #expect(!scan || !reset)
        } catch is CancellationError {
            #expect(scan && reset)
        }
        #expect(await index.save())
        #expect(await index.indexedFileCount == 0)
        #expect(await SemanticIndex(configuration: config).search("quartz").isEmpty)
        #expect(tree.snapshot() == before)
    }

    @Test(arguments: [false, true])
    func aSnippetCannotOutliveItsDocument(replace: Bool) async throws {
        let tree = try TestTree("documents/quartz.txt", "store/")
        let url = tree.url("documents/quartz.txt")
        try Data("A passage about rivers.".utf8).write(to: url)
        let config = configuration(tree)
        let calculation = Calculation(holdCall: 2)
        defer { calculation.release.signal() }
        let writer = Embedder(label: "strata.tests.snippet", qos: .utility, sentences: false) { _, _ in PassageEmbedding() }
        let index = SemanticIndex(configuration: config, indexEmbedder: writer, queryEmbedder: calculation.embedder())
        await index.refresh(url)
        // The query matches the filename alone. Its second embedding call scores the snippet.
        let search = Task { await index.search("quartz") }
        try await calculation.waitUntilStarted()
        await index.forget(url)
        if replace {
            try Data("A passage about metals.".utf8).write(to: url)
            await index.refresh(url)
        }
        calculation.release.signal()
        #expect(await search.value.isEmpty)
        if replace { #expect(await index.search("quartz").first?.snippet.contains("metals") == true) }
    }

    @Test func aCancelledSearchDoesNotPublishOrBlockTheNextQuery() async throws {
        let tree = try TestTree("store/")
        try SemanticFixture.write(SemanticFixture.make(passages: 10, sentences: false, root: tree.root), to: tree.url("store"))
        var configuration = SemanticIndex.Configuration(roots: [tree.root], storage: .shared)
        configuration.storeDirectory = tree.url("store")
        let calculation = Calculation()
        defer { calculation.release.signal() }
        let index = SemanticIndex(configuration: configuration, queryEmbedder: calculation.embedder())
        let returned = DispatchSemaphore(value: 0)
        let task = Task {
            let result = await index.search("old query")
            returned.signal()
            return result
        }
        try await calculation.waitUntilStarted()
        task.cancel()
        #expect(try await TestWork.run { returned.wait(timeout: .now() + 20) == .success })
        calculation.release.signal()
        #expect(await task.value.isEmpty)
        let result = await index.search("stratamemoryprobe", limit: 1)
        #expect(result.first?.url.lastPathComponent == "document-5.txt")
        #expect(tree.snapshot() == ["store/", "store/index.sealed"])
    }
}
