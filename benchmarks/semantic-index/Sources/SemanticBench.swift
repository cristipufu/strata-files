import CryptoKit
import Darwin
import Foundation
import IndexBenchMetrics
import StrataAI

@main
struct SemanticBench {
    struct Measurement: Encodable {
        let processed: Int
        let indexed: Int
        let checkpoints: [Int]
        let storeBytes: Int64
        let wordBytes, sentenceBytes: Int
        let physicalBytes, logicalBytes, cpuNanoseconds, wallNanoseconds, peakBytes, footprintBytes: UInt64
        let queryBytes, idleBytes, queryCpuNanoseconds: UInt64?
        let sqlite: DatabaseWrites
        let namesDigest: String?
        let firstHit: String?
    }

    static func main() async {
        do {
            try IndexWriteCounters.installTrace()
            guard let input = try FileHandle.standardInput.readToEnd() else { throw BenchError("Expected a workload on stdin") }
            let workload = try JSONDecoder().decode(Workload.self, from: input)
            let result = try await measure(workload)
            try FileHandle.standardOutput.write(contentsOf: JSONEncoder().encode(result))
        } catch {
            try? FileHandle.standardError.write(contentsOf: Data("Semantic benchmark failed. \(error)\n".utf8))
            exit(1)
        }
    }

    private static func measure(_ workload: Workload) async throws -> Measurement {
        let scan = Scan(workload)
        let index = try makeIndex(workload, scan: scan)
        if workload.warm { _ = await index.search("") }
        guard DatabaseWrites().writeCalls == 0 else { throw BenchError("Unexpected setup writes") }
        let start = try ProcessUsage(pid: getpid())
        let begin = DispatchTime.now().uptimeNanoseconds
        let scopedHit = try await perform(workload, index: index, scan: scan)
        let elapsed = DispatchTime.now().uptimeNanoseconds - begin
        let end = try ProcessUsage(pid: getpid())
        guard end.physicalBytes >= start.physicalBytes, end.logicalBytes >= start.logicalBytes,
              end.cpuNanoseconds >= start.cpuNanoseconds else { throw BenchError("Process counters decreased") }
        let peak = try ProcessUsage.peakBytes(pid: getpid())
        let footprint = try ProcessUsage.footprintBytes(pid: getpid())
        let sqlite = DatabaseWrites()
        let vectors = await index.vectorStorageBytes
        let search = workload.action == .reopen ? try await verifySearch(workload.query, in: index) : nil
        return Measurement(processed: scan.processed, indexed: await index.indexedFileCount, checkpoints: scan.checkpoints,
                           storeBytes: await index.storeSize(), wordBytes: vectors.word, sentenceBytes: vectors.sentence,
                           physicalBytes: end.physicalBytes - start.physicalBytes, logicalBytes: end.logicalBytes - start.logicalBytes,
                           cpuNanoseconds: end.cpuNanoseconds - start.cpuNanoseconds, wallNanoseconds: elapsed, peakBytes: peak,
                           footprintBytes: footprint, queryBytes: search?.queryBytes, idleBytes: search?.idleBytes,
                           queryCpuNanoseconds: search?.cpuNanoseconds, sqlite: sqlite,
                           namesDigest: search?.namesDigest, firstHit: search?.firstHit ?? scopedHit)
    }

    private static func makeIndex(_ workload: Workload, scan: Scan) throws -> SemanticIndex {
        let configuration = try workload.configuration()
        if workload.action == .interruptTransaction { try workload.interruptTransaction(configuration) }
        let synthetic = workload.model == .native ? nil :
            Embedder(label: "dev.strata.bench", qos: .utility, sentences: configuration.sentenceEmbeddings, calculate: Workload.embedding)
        // A random vector for a unique receipt number would rank unrelated passages by chance.
        // Verify these markers through the keyword signal, as for an out-of-vocabulary word.
        let query = workload.model == .native ? nil :
            Embedder(label: "dev.strata.bench.query", qos: .utility, sentences: false) { _, _ in PassageEmbedding() }
        return SemanticIndex(configuration: configuration, indexEmbedder: synthetic, queryEmbedder: query, now: { scan.now })
    }

    private static func perform(_ workload: Workload, index: SemanticIndex, scan: Scan) async throws -> String? {
        switch workload.action {
        case .reopen:
            _ = await index.search("")
        case .scope:
            let folder = URL(filePath: workload.root, directoryHint: .isDirectory).appending(path: "documents/project")
            return try await firstHit(workload.query, in: index, folder: folder)
        case .update, .cancel, .stop, .interruptTransaction:
            do {
                try await index.update(progress: scan.report)
                guard workload.action == .update else { throw BenchError("Did not reach the interruption point") }
            } catch is CancellationError where workload.action == .cancel {}
        }
        return nil
    }

    private static func firstHit(_ query: String, in index: SemanticIndex, folder: URL? = nil) async throws -> String {
        guard let match = await index.search(query, in: folder, limit: 1).first,
              match.snippet.contains(query) else { throw BenchError("Missing passage marker") }
        return match.url.lastPathComponent
    }

    private struct SearchSample {
        let namesDigest, firstHit: String
        let queryBytes, idleBytes, cpuNanoseconds: UInt64
    }

    /// The cold load, the name check and the warm query are separate measurements.
    private static func verifySearch(_ query: String, in index: SemanticIndex) async throws -> SearchSample {
        let names = await index.explain("river").map(\.url.lastPathComponent).sorted().joined(separator: "\n")
        let digest = SHA256.hash(data: Data(names.utf8)).map { String(format: "%02x", $0) }.joined()
        let start = try ProcessUsage(pid: getpid()).cpuNanoseconds
        let hit = try await firstHit(query, in: index)
        let end = try ProcessUsage(pid: getpid()).cpuNanoseconds
        guard end >= start else { throw BenchError("Process CPU counter decreased") }
        let queryBytes = try ProcessUsage.footprintBytes(pid: getpid())
        let count = await index.indexedFileCount
        await index.releaseSearchCache()
        let idle = await index.vectorStorageBytes
        guard idle == (0, 0), await index.indexedFileCount == count else {
            throw BenchError("Idle search kept passage rows or lost documents")
        }
        return SearchSample(namesDigest: digest, firstHit: hit, queryBytes: queryBytes,
                            idleBytes: try ProcessUsage.footprintBytes(pid: getpid()), cpuNanoseconds: end - start)
    }
}
