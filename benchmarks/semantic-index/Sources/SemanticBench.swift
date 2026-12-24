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
        let physicalBytes, logicalBytes, cpuNanoseconds, wallNanoseconds, peakBytes: UInt64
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
        let configuration = try workload.configuration()
        if workload.action == .interruptTransaction { try workload.interruptTransaction(configuration) }
        let synthetic = workload.model == .native ? nil :
            Embedder(label: "dev.strata.bench", qos: .utility, sentences: configuration.sentenceEmbeddings, calculate: Workload.embedding)
        // A random vector for a unique receipt number would rank unrelated passages by chance.
        // Verify these markers through the keyword signal, as for an out-of-vocabulary word.
        let query = workload.model == .native ? nil :
            Embedder(label: "dev.strata.bench.query", qos: .utility, sentences: false) { _, _ in PassageEmbedding() }
        let scan = Scan(workload)
        let index = SemanticIndex(configuration: configuration, indexEmbedder: synthetic, queryEmbedder: query, now: { scan.now })
        if workload.warm { _ = await index.search("") }
        guard DatabaseWrites().writeCalls == 0 else { throw BenchError("Unexpected setup writes") }
        let start = try ProcessUsage(pid: getpid())
        let begin = DispatchTime.now().uptimeNanoseconds
        if workload.action == .reopen {
            _ = await index.search("")
        } else {
            do {
                try await index.update(progress: scan.report)
                guard workload.action == .update else { throw BenchError("Did not reach the interruption point") }
            } catch is CancellationError where workload.action == .cancel {}
        }
        let elapsed = DispatchTime.now().uptimeNanoseconds - begin
        let end = try ProcessUsage(pid: getpid())
        guard end.physicalBytes >= start.physicalBytes, end.logicalBytes >= start.logicalBytes,
              end.cpuNanoseconds >= start.cpuNanoseconds else { throw BenchError("Process counters decreased") }
        let peak = try ProcessUsage.peakBytes(pid: getpid())
        let sqlite = DatabaseWrites()
        let vectors = await index.vectorStorageBytes
        var digest: String?
        var hit: String?
        if workload.action == .reopen {
            // Search and verify all names in the new process after measuring just the cold load.
            let names = await index.explain("river").map(\.url.lastPathComponent).sorted().joined(separator: "\n")
            digest = SHA256.hash(data: Data(names.utf8)).map { String(format: "%02x", $0) }.joined()
            guard let match = await index.search(workload.query, limit: 1).first,
                  match.snippet.contains(workload.query) else { throw BenchError("Missing passage marker") }
            hit = match.url.lastPathComponent
        }
        return Measurement(processed: scan.processed, indexed: await index.indexedFileCount, checkpoints: scan.checkpoints,
                           storeBytes: await index.storeSize(), wordBytes: vectors.word, sentenceBytes: vectors.sentence,
                           physicalBytes: end.physicalBytes - start.physicalBytes, logicalBytes: end.logicalBytes - start.logicalBytes,
                           cpuNanoseconds: end.cpuNanoseconds - start.cpuNanoseconds, wallNanoseconds: elapsed, peakBytes: peak,
                           sqlite: sqlite, namesDigest: digest, firstHit: hit)
    }
}
