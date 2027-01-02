import CoreServices
import CryptoKit
import Darwin
import Foundation
import StrataIndex
import StrataModel
import StrataSupport
import os

/// Runs in its own process so kernel I/O accounting includes the rollback journal and only this workload.
@main struct IndexReplayCheck {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    nonisolated private static let journal = ["fixture"]
    private static let start: UInt64 = 100
    private static let batches = 288
    private static let eventsPerBatch = 1000
    private static let writeBudget = 2 * 1024 * 1024

    static func main() async {
        do {
            let args = CommandLine.arguments
            if args.count > 1 {
                guard (3...4).contains(args.count), let rounds = args.count == 4 ? Int(args[3]) : SustainedIndexCheck.releaseRounds else {
                    throw Failure("Supply a workload, fixture directory and optional positive checkpoint count")
                }
                let workload = try SustainedIndexCheck(URL(fileURLWithPath: args[2], isDirectory: true), rounds: rounds)
                switch args[1] {
                case "--sustained-seed": try workload.seed()
                case "--sustained-generator": try workload.generate()
                case "--sustained-writer": try await workload.writeAndExit(measuringTransactions: args.count == 4)
                case "--sustained-reopen":
                    let result = try await workload.reopen()
                    var output = try JSONEncoder().encode(result)
                    output.append(10)
                    try FileHandle.standardOutput.write(contentsOf: output)
                    if !result.withinBudget { exit(2) }
                default: throw Failure("Unknown benchmark mode")
                }
                return
            }
            for entries in [12_000, 120_000] { try await check(surroundingEntries: entries) }
        } catch {
            FileHandle.standardError.write(Data("Index replay check failed: \(error)\n".utf8))
            exit(1)
        }
    }

    private static func check(surroundingEntries: Int) async throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: RealPath.of(fm.temporaryDirectory.path)).appending(path: UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let state = root.appending(path: ".state"), project = root.appending(path: "project")
        for folder in [state, project, root.appending(path: "other")] {
            try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        }
        let beforeRename = project.appending(path: "old-projectneedle.swift")
        let afterRename = project.appending(path: "new-projectneedle.swift")
        let stable = project.appending(path: "stable.swift").path
        try Data().write(to: beforeRename)
        try Data().write(to: URL(fileURLWithPath: stable))
        let storage = SecureStorage.Context(directory: state, caches: state, key: SymmetricKey(size: .bits256))
        let config = IndexConfig(roots: [root.path], excluded: [state.path], noise: [],
                                 file: storage.url(IndexPersistence.cacheName), storage: storage)
        try seed(root: root.path, entries: surroundingEntries, config: config)

        let reads = OSAllocatedUnfairLock(initialState: [String]())
        let stores = OSAllocatedUnfairLock(initialState: [IndexStore]())
        let worker = IndexWorker(saveInterval: .infinity, readDirectory: { path, items, names, buffer, stop in
            reads.withLock { $0.append(path) }
            return BulkDirectoryReader.readIndexedDirectory(path, items: &items, names: &names, buffer: buffer, shouldStop: stop)
        }, startEvents: { _, _ in true }, journal: { _ in journal })
        worker.onStore = { store in stores.withLock { $0.append(store) } }
        await withCheckedContinuation { done in worker.start(config) { done.resume() } }
        guard let current = stores.withLock({ $0.first }), current.read({ $0.count }) >= surroundingEntries,
              let stableID = current.read({ $0.lookup(stable) }) else {
            throw Failure("Seeded index missing on startup")
        }
        try fm.moveItem(at: beforeRename, to: afterRename)
        let before = try writes()
        let end = replay(project: project.path, excluded: state.path + "/transient", into: worker)
        await withCheckedContinuation { done in worker.saveWhenIdle { done.resume() } }
        let after = try writes()
        let logical = after.ri_logical_writes - before.ri_logical_writes
        let physical = after.ri_diskio_byteswritten - before.ri_diskio_byteswritten
        print("project replay, entries=\(surroundingEntries), logical bytes=\(logical), physical bytes=\(physical)")
        guard logical < writeBudget, physical < writeBudget else { throw Failure("Exceeded the per-replay write budget") }
        guard reads.withLock({ $0 }) == [project.path], stores.withLock({ $0.count }) == 1 else {
            throw Failure("Replay enumerated another directory or replaced the store")
        }
        let (saved, header) = try IndexPersistence.load(from: config.file, storage: storage)
        guard header.eventID == end, header.repair == nil else { throw Failure("Incomplete replay checkpoint") }
        for store in [current, saved] {
            let hits = IndexSearch.run(.parse("projectneedle"), in: store, limit: 10).hits
            guard store.read({ $0.lookup(stable) }) == stableID, hits.map(\.path) == [afterRename.path] else {
                throw Failure("Renamed file or stable entry identity differs from disk")
            }
        }
    }

    private static func seed(root: String, entries: Int, config: IndexConfig) throws {
        let store = IndexStore(fileDetail: .searchableFiles)
        let id = store.write { $0.addRoot(path: root, mtime: 0) }
        IndexScanner(store: store, excluded: config.excluded, noiseFolders: []).scan([(id, root)], threads: 1)
        try store.write { columns in
            guard let other = columns.lookup(root + "/other") else { throw Failure("Missing fixture directory") }
            var names: [UInt8] = [], files: [ScannedItem] = []
            for n in 0..<entries {
                let name = "unrelated-\(n).swift".utf8
                files.append(ScannedItem(nameOffset: names.count, nameLength: name.count, isDirectory: false,
                                         isPackage: false, isSymlink: false, isHidden: false, isMountPoint: false,
                                         size: 12, mtime: 1, allocatedSize: 4096))
                names.append(contentsOf: name)
            }
            names.withUnsafeBytes { _ = columns.appendChildren(files, nameBuffer: $0, of: other) }
            columns.aggregate()
        }
        try IndexPersistence.save(store, eventID: start, journal: journal, excluded: config.excluded.sorted(),
                                  to: config.file, storage: config.storage)
    }

    private static func replay(project: String, excluded: String, into worker: IndexWorker) -> UInt64 {
        for batch in 0..<batches {
            let base = start + UInt64(batch * eventsPerBatch)
            worker.receive((1...eventsPerBatch).map {
                .init(path: $0.isMultiple(of: 8) ? excluded : project, flags: 0, id: base + UInt64($0))
            })
        }
        let end = start + UInt64(batches * eventsPerBatch) + 1
        worker.receive([.init(path: "", flags: FSEventStreamEventFlags(kFSEventStreamEventFlagHistoryDone), id: end)])
        return end
    }

    static func writes() throws -> rusage_info_v4 {
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
        }
        guard result == 0 else { throw POSIXError(.EIO) }
        return info
    }
}
