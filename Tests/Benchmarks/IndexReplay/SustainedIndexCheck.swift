import CoreServices
import CryptoKit
import Darwin
import Foundation
import IndexBenchMetrics
import os
import StrataIndex
import StrataModel
import StrataSupport

/// The writer ends without a shutdown save. Another process reopens its database, verifies the last
/// committed result and resumes from that exact event cursor. These fixtures never watch real folders.
struct SustainedIndexCheck {
    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    private static let repositories = 8
    static let releaseRounds = 240
    private let rounds: Int
    private static let filesPerRepository = 15_000
    struct Measurement: Codable {
        let checkpoints: Int
        let repositories: Int
        let physicalBytes: UInt64
        let logicalBytes: UInt64
        let finalFoldBytes: UInt64
        let physicalLimitBytes: UInt64
        let logicalLimitBytes: UInt64
        let samples: [IndexWriteCounters]?

        var withinBudget: Bool { physicalBytes < physicalLimitBytes && logicalBytes < logicalLimitBytes }
    }

    // Per eight-repository checkpoint, compared with 1.29 MB physically and 0.91 MB logically in 0.8.12.
    private static let physicalBytesPerSave = 384 * 1024
    private static let logicalBytesPerSave = 320 * 1024
    private nonisolated static let journal = ["sustained-fixture"]
    private static let start: UInt64 = 10
    private static let key = SymmetricKey(data: Data(repeating: 19, count: 32))

    private let root: URL
    private let config: IndexConfig

    init(_ root: URL, rounds: Int) throws {
        guard rounds > 0, rounds <= Int.max / Self.physicalBytesPerSave else { throw Failure("Invalid sustained checkpoint count") }
        self.root = root
        self.rounds = rounds
        // The parent test made a new, empty private directory for this exchange.
        guard root.lastPathComponent == "sustained", root.deletingLastPathComponent().lastPathComponent.hasPrefix("strata-test-"),
              RealPath.of(root.path) == root.path else { throw Failure("Expected a private sustained-workload fixture") }
        let state = root.appending(path: "state")
        let storage = SecureStorage.Context(directory: state, caches: state, key: Self.key)
        config = IndexConfig(roots: [root.path], excluded: [state.path], noise: [], file: storage.url(IndexPersistence.cacheName), storage: storage)
    }

    private func repo(_ n: Int) -> URL { root.appending(path: "repository-\(n)") }
    private var referenceFile: URL { config.file.deletingLastPathComponent().appending(path: "stable-entry-ids.json") }
    private var measurementFile: URL { config.file.deletingLastPathComponent().appending(path: "write-measurement.json") }
    private func generated(_ n: Int) -> String { "artifact-\(n % 2).bin" }
    private func downloaded(_ n: Int) -> String { "download-\(n % 2).zip" }

    func seed() throws {
        let fm = FileManager.default
        for n in 0..<Self.repositories {
            let project = repo(n)
            try fm.createDirectory(at: project.appending(path: "library"), withIntermediateDirectories: true)
            try fm.createDirectory(at: project.appending(path: "build"), withIntermediateDirectories: false)
        }
        let store = IndexStore(fileDetail: .searchableFiles)
        let rootID = store.write { $0.addRoot(path: root.path, mtime: 0) }
        let scanner = IndexScanner(store: store, excluded: config.excluded, noiseFolders: [])
        scanner.scan([(rootID, root.path)], threads: 1)
        let names = (0..<Self.filesPerRepository).map { Array("dependency-\($0)".utf8) }
        var entries: [ScannedItem] = [], bytes: [UInt8] = []
        for name in names {
            entries.append(ScannedItem(nameOffset: bytes.count, nameLength: name.count, isDirectory: false, isPackage: false,
                                       isSymlink: false, isHidden: false, isMountPoint: false, size: 12, mtime: 1, allocatedSize: 4096))
            bytes.append(contentsOf: name)
        }
        for n in 0..<Self.repositories {
            let project = repo(n)
            let (library, build) = try store.read { columns in
                guard let library = columns.lookup(project.appending(path: "library").path),
                      let build = columns.lookup(project.appending(path: "build").path) else { throw Failure("Missing seeded directory") }
                return (library, build)
            }
            store.write { columns in bytes.withUnsafeBytes { _ = columns.appendChildren(entries, nameBuffer: $0, of: library) } }
            let folder = project.appending(path: "build")
            for name in [generated(0), downloaded(0), "stable.swift"] { try Data([0]).write(to: folder.appending(path: name)) }
            scanner.scan([(build, folder.path)], threads: 1)
        }
        store.write { $0.aggregate() }
        let originalIDs = try stableFiles(in: store).map(\.id)
        try JSONEncoder().encode(originalIDs).write(to: referenceFile)
        try IndexPersistence.save(store, eventID: Self.start, journal: Self.journal, excluded: config.excluded.sorted(), to: config.file, storage: config.storage)
    }

    private func startWorker() async throws -> (IndexWorker, IndexStore) {
        let received = OSAllocatedUnfairLock(initialState: [IndexStore]())
        let worker = IndexWorker(saveInterval: .infinity, startEvents: { _, _ in true }, journal: { _ in Self.journal })
        worker.onStore = { store in received.withLock { $0.append(store) } }
        await withCheckedContinuation { done in worker.start(config) { done.resume() } }
        guard let store = received.withLock({ $0.count == 1 ? $0[0] : nil }), store.read({ $0.count >= Self.filesPerRepository * Self.repositories }) else {
            throw Failure("Lost the seeded index")
        }
        return (worker, store)
    }

    /// Keep writes that create the inputs out of the indexer's kernel counters.
    private final class Generator {
        private let process = Process()
        private let input: FileHandle
        private let reply: FileHandle

        init(_ root: URL, rounds: Int) throws {
            let commands = Pipe(), replies = Pipe()
            input = commands.fileHandleForWriting
            reply = replies.fileHandleForReading
            process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
            process.arguments = ["--sustained-generator", root.path, String(rounds)]
            process.standardInput = commands
            process.standardOutput = replies
            try process.run()
            try commands.fileHandleForReading.close()
            try replies.fileHandleForWriting.close()
        }

        var pid: pid_t { process.processIdentifier }

        func apply(_ round: Int) throws {
            try input.write(contentsOf: Data("\(round)\n".utf8))
            guard try reply.read(upToCount: 1) == Data([1]) else { throw Failure("Workload generator exited before applying its changes") }
        }

        func finish() throws {
            try input.close()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw Failure("Workload generator failed") }
        }
    }

    func generate() throws {
        while let command = readLine() {
            guard let round = Int(command), (1...rounds + 2).contains(round) else { throw Failure("Invalid workload round") }
            let fm = FileManager.default
            for n in 0..<Self.repositories {
                let folder = repo(n).appending(path: "build")
                try fm.moveItem(at: folder.appending(path: generated(round - 1)), to: folder.appending(path: generated(round)))
                try fm.removeItem(at: folder.appending(path: downloaded(round - 1)))
                let payload = Data(repeating: UInt8(round % 251), count: round % 192 + 1)
                try payload.write(to: folder.appending(path: downloaded(round)))
                try payload.write(to: folder.appending(path: "stable.swift"))
            }
            try FileHandle.standardOutput.write(contentsOf: Data([1]))
        }
    }

    private func reconcile(_ round: Int, worker: IndexWorker) async {
        for n in 0..<Self.repositories {
            let folder = repo(n).appending(path: "build")
            worker.receive([.init(path: folder.path, flags: 0, id: cursor(round, n))])
        }
        await withCheckedContinuation { done in worker.saveWhenIdle { done.resume() } }
    }

    private func cursor(_ round: Int, _ repository: Int) -> UInt64 {
        Self.start + UInt64((round - 1) * Self.repositories + repository + 1)
    }

    private func stableFiles(in store: IndexStore) throws -> [(id: Int32, size: Int64)] {
        try store.read { columns in
            try (0..<Self.repositories).map { repository in
                let path = repo(repository).appending(path: "build/stable.swift").path
                guard let id = columns.lookup(path) else { throw Failure("Lost the stable file in repository \(repository)") }
                return (id, columns.sizes[Int(id)].bytes)
            }
        }
    }

    private func verify(_ round: Int, store: IndexStore) throws {
        let expectedIDs = try JSONDecoder().decode([Int32].self, from: Data(contentsOf: referenceFile))
        let files = try stableFiles(in: store)
        guard files.map(\.id) == expectedIDs, files.allSatisfy({ $0.size == Int64(round % 192 + 1) }) else {
            throw Failure("Stable entry IDs or sizes changed unexpectedly at round \(round)")
        }
        for name in [generated(round), downloaded(round), "stable.swift"] {
            let wanted = Set((0..<Self.repositories).map { repo($0).appending(path: "build/" + name).path })
            let actual = Set(IndexSearch.run(.parse(name), in: store, limit: 32).hits.map(\.path))
            guard wanted == actual else { throw Failure("Incorrect search results at round \(round) for \(name)") }
        }
        let stale = [generated(round - 1), downloaded(round - 1)]
        for name in stale where !IndexSearch.run(.parse(name), in: store, limit: 1).hits.isEmpty {
            throw Failure("Retired filename remained searchable")
        }
    }

    func writeAndExit(measuringTransactions: Bool) async throws {
        if measuringTransactions { try IndexWriteCounters.installTrace() }

        let (worker, store) = try await startWorker()
        worker.receive([.init(path: "", flags: UInt32(kFSEventStreamEventFlagHistoryDone), id: Self.start)])
        let generator = try Generator(root, rounds: rounds)
        var samples: [IndexWriteCounters]? = measuringTransactions ? [] : nil
        try samples?.append(IndexWriteCounters(writerPID: generator.pid))
        let before = try IndexReplayCheck.writes()
        for round in 1...rounds {
            try generator.apply(round)
            await reconcile(round, worker: worker)
            try samples?.append(IndexWriteCounters(writerPID: generator.pid))
        }
        let beforeFold = try IndexReplayCheck.writes()
        try IndexPersistence.foldPendingChanges(in: config.file, storage: config.storage)
        let after = try IndexReplayCheck.writes()
        try samples?.append(IndexWriteCounters(writerPID: generator.pid))
        let folding = after.ri_diskio_byteswritten - beforeFold.ri_diskio_byteswritten
        let physical = after.ri_diskio_byteswritten - before.ri_diskio_byteswritten
        let logical = after.ri_logical_writes - before.ri_logical_writes
        let measurement = Measurement(checkpoints: rounds, repositories: Self.repositories, physicalBytes: physical, logicalBytes: logical,
                                      finalFoldBytes: folding, physicalLimitBytes: UInt64(rounds * Self.physicalBytesPerSave),
                                      logicalLimitBytes: UInt64(rounds * Self.logicalBytesPerSave), samples: samples)
        try JSONEncoder().encode(measurement).write(to: measurementFile)
        try verify(rounds, store: store)
        // Leave one committed batch above the folded snapshot. Change disk again, then die inside
        // the next encrypted write. The next process must recover the first batch and replay the second.
        try generator.apply(rounds + 1)
        await reconcile(rounds + 1, worker: worker)
        try generator.apply(rounds + 2)
        try generator.finish()
        guard let id = store.read({ $0.lookup(repo(0).appending(path: "build/stable.swift").path) }) else { throw Failure("Missing stable file") }
        store.write { $0.sizes[Int(id)].bytes = 999_999 }
        let rollback = config.file.path + "-journal"
        try IndexPersistence.save(store, eventID: cursor(rounds + 2, Self.repositories - 1), journal: Self.journal,
                                  excluded: config.excluded.sorted(), to: config.file, storage: config.storage) {
            if FileManager.default.fileExists(atPath: rollback) { _exit(0) }
        }
        throw Failure("Failed to interrupt an open disk transaction")
    }

    func reopen() async throws -> Measurement {
        let (loaded, header) = try IndexPersistence.load(from: config.file, storage: config.storage)
        guard header.eventID == cursor(rounds + 1, Self.repositories - 1), header.journal == Self.journal else { throw Failure("Lost durable event cursor") }
        try verify(rounds + 1, store: loaded)
        let (worker, store) = try await startWorker()
        worker.receive([.init(path: "", flags: UInt32(kFSEventStreamEventFlagHistoryDone), id: header.eventID)])
        await reconcile(rounds + 2, worker: worker)
        try verify(rounds + 2, store: store)
        let measurement = try JSONDecoder().decode(Measurement.self, from: Data(contentsOf: measurementFile))
        guard measurement.checkpoints == rounds else { throw Failure("Incorrect checkpoint count in the saved measurement") }
        return measurement
    }
}
