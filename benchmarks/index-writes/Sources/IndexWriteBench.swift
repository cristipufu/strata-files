import IndexBenchMetrics
import Darwin
import Foundation
import StrataIndex

@main struct IndexWriteBench {
    struct Request: Decodable {
        enum Action: String, Decodable { case sample, checkpoint, cursorOnly, fold }
        let action: Action
        let folders: [String]?
    }
    struct Sample: Encodable { let cursor: UInt64; let counters: IndexWriteCounters }
    struct Verification: Encodable { let verifiedFiles: Int; let durableCursor: UInt64 }

    static func send<T: Encodable>(_ value: T) throws {
        var bytes = try JSONEncoder().encode(value)
        bytes.append(10)
        try FileHandle.standardOutput.write(contentsOf: bytes)
    }

    static func main() async {
        do { try await run() }
        catch {
            FileHandle.standardError.write(Data("Index write benchmark failed: \(error)\n".utf8))
            exit(1)
        }
    }

    static func run() async throws {
        let args = CommandLine.arguments
        guard (4...6).contains(args.count) else { throw BenchError("Run benchmarks/index-writes/run.py") }
        let index = try BenchmarkIndex(directory: args[2], token: args[3])
        if args[1] == "explain", args.count == 4 {
            try send(index.explain())
            return
        }
        if args[1] == "verify", args.count == 6, let minimum = UInt64(args[4]), let maximum = UInt64(args[5]), minimum <= maximum {
            let result = try index.verify(cursors: minimum...maximum)
            try send(Verification(verifiedFiles: result.files, durableCursor: result.cursor))
            return
        }
        guard args[1] == "serve", args.count == 5, let surrounding = Int(args[4]) else {
            throw BenchError("Invalid benchmark arguments")
        }
        try IndexWriteCounters.installTrace()
        let writer = getppid()
        try index.seed(surrounding: surrounding)
        guard IndexWriteCounters.tracedDatabaseBytes > 0 else { throw BenchError("SQLCipher writes did not reach the trace") }
        let (worker, store) = try await index.startWorker()
        var cursor = BenchmarkIndex.startCursor
        func sample() throws { try send(Sample(cursor: cursor, counters: IndexWriteCounters(writerPID: writer))) }
        try sample()
        while let command = readLine() {
            let request = try JSONDecoder().decode(Request.self, from: Data(command.utf8))
            switch request.action {
            case .sample: break
            case .checkpoint:
                guard let folders = request.folders, Set(folders).isSubset(of: ["left", "right"]), Set(folders).count == folders.count else {
                    throw BenchError("Unexpected benchmark folder")
                }
                for folder in folders {
                    cursor += 1
                    worker.receive([.init(path: index.root.appending(path: folder).path, flags: 0, id: cursor)])
                }
                await index.flush(worker)
            case .fold: try index.fold()
            case .cursorOnly:
                cursor += 1
                try index.persistCursor(cursor, in: store)
            }
            try sample()
        }
    }
}
