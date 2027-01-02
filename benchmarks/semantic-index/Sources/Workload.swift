import CryptoKit
import Foundation
import IndexBenchMetrics
import StrataAI
import StrataIndex
import StrataModel
import Synchronization

nonisolated struct Workload: Decodable {
    enum Action: String, Decodable { case update, reopen, scope, cancel, stop, interruptTransaction }
    enum Model: String, Decodable { case word, both, native }
    let root: String
    let key: Data
    let action: Action
    let model: Model
    let checkpointEvery: Int
    let stopAfter: Int
    let warm: Bool
    let query: String

    func configuration() throws -> SemanticIndex.Configuration {
        let folder = URL(filePath: root, directoryHint: .isDirectory)
        let parent = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        guard folder.deletingLastPathComponent().resolvingSymlinksInPath().path == parent.path,
              folder.lastPathComponent.hasPrefix("strata-semantic-"),
              folder.resolvingSymlinksInPath().lexicallyStandardized == folder.lexicallyStandardized,
              key.count == 32, checkpointEvery >= 0, stopAfter >= 0 else { throw BenchError("Invalid benchmark fixture") }
        let storage = SecureStorage.Context(directory: folder.appending(path: "state"), caches: folder.appending(path: "cache"),
                                            key: SymmetricKey(data: key))
        var config = SemanticIndex.Configuration(roots: [folder.appending(path: "documents")], storage: storage)
        config.sentenceEmbeddings = model == .both
        config.extraction.metadata = true
        if model != .native { config.throttle = .zero }
        return config
    }

    /// Keep the real embedding queue and Float16 path. The synthetic calculation varies with
    /// passage contents and generates a unit vector without requiring a downloaded model.
    static func embedding(_ text: String, _ includeSentences: Bool) -> PassageEmbedding {
        var seed: UInt64 = 5381
        for byte in text.utf8 { seed = seed &* 33 &+ UInt64(byte) }
        func vector(_ dimension: Int) -> [Float] {
            var result = [Float](repeating: 0, count: dimension)
            let magnitude = 1 / sqrt(Float(dimension))
            for i in result.indices {
                result[i] = seed & 1 == 0 ? magnitude : -magnitude
                seed = seed &* 6364136223846793005 &+ 1442695040888963407
                seed ^= seed >> 29
            }
            return result
        }
        return PassageEmbedding(word: vector(Embedder.wordDimension),
                                sentence: includeSentences ? vector(Embedder.sentenceDimension) : nil)
    }

    /// Force dirty pages out of SQLite's cache while the rollback journal still owns the
    /// previous values. The parent verifies both the journal and the next process's results.
    func interruptTransaction(_ config: SemanticIndex.Configuration) throws {
        let database = ContentIndexDatabase(directory: config.storeDirectory, storage: config.storage,
                                            embeddings: Embedder.revision, sentences: config.sentenceEmbeddings)
        let revision = try database.load { _ in throw BenchError("Unexpected legacy fixture") } document: { _, _ in }
        guard case .database = revision else { throw BenchError("Missing recovery fixture") }
        let initial = IndexWriteCounters.tracedDatabaseBytes
        _ = try database.commit(replacing: revision) { write in
            let bytes = Data(repeating: 0x5a, count: 128 << 10)
            for id in 1...128 {
                try write(id, bytes)
                if IndexWriteCounters.tracedDatabaseBytes > initial { _exit(46) }
            }
            throw BenchError("No dirty page reached the database during the interrupted transaction")
        }
    }
}

nonisolated final class Scan: Sendable {
    private struct State {
        var clock = ContinuousClock.now
        var processed = 0
        var writes = IndexWriteCounters.tracedDatabaseBytes
        var intervals: [Int] = []
    }
    private let state = Mutex(State())
    private let workload: Workload

    init(_ workload: Workload) { self.workload = workload }

    var now: ContinuousClock.Instant { workload.model == .native ? .now : state.withLock { $0.clock } }
    var processed: Int { state.withLock { $0.processed } }
    var checkpoints: [Int] { state.withLock { $0.intervals } }

    func report(_ progress: SemanticIndexProgress) {
        let processed = progress.processed
        state.withLock { state in
            let written = IndexWriteCounters.tracedDatabaseBytes
            if written > state.writes { state.intervals.append(processed) }
            state.writes = written
            state.processed = processed
            if progress.phase == .indexing, workload.checkpointEvery > 0,
               (processed + 1).isMultiple(of: workload.checkpointEvery) {
                state.clock += .seconds(30)
            }
        }
        guard progress.phase == .indexing, processed == workload.stopAfter else { return }
        switch workload.action {
        case .cancel: withUnsafeCurrentTask { $0?.cancel() }
        case .stop: _exit(45)
        default: break
        }
    }
}
