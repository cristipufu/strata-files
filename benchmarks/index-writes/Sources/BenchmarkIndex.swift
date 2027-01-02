import CoreServices
import CryptoKit
import Darwin
import Foundation
import IndexBenchMetrics
import os
import StrataIndex
import StrataModel
import StrataSupport

struct BenchmarkIndex {
    static let startCursor: UInt64 = 100
    nonisolated static let journal = ["index-write-benchmark"]
    let fixture: URL
    let root: URL
    let config: IndexConfig

    init(directory: String, token: String) throws {
        guard UUID(uuidString: token) != nil else { throw BenchError("Invalid fixture token") }
        let base = URL(filePath: directory, directoryHint: .isDirectory)
        guard RealPath.of(directory) == directory, base.lastPathComponent.hasPrefix("strata-index-cost-") else {
            throw BenchError("Expected the runner’s temporary fixture")
        }
        var info = stat()
        guard lstat(directory, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o777 == 0o700,
              try String(contentsOf: base.appending(path: ".fixture"), encoding: .utf8) == token else {
            throw BenchError("Unowned benchmark fixture")
        }
        fixture = base
        root = base.appending(path: "files", directoryHint: .isDirectory)
        let state = base.appending(path: "state", directoryHint: .isDirectory)
        for folder in [root, state] {
            guard RealPath.of(folder.path) == folder.path else { throw BenchError("Invalid fixture directory") }
        }
        // Public, disposable fixture key. Never access the application's keychain or preferences.
        let storage = Self.storage(in: state)
        config = IndexConfig(roots: [root.path], excluded: [], noise: [], file: storage.url(IndexPersistence.cacheName), storage: storage)
    }

    private static func storage(in state: URL) -> SecureStorage.Context {
        SecureStorage.Context(directory: state, caches: state, key: SymmetricKey(data: Data(repeating: 7, count: 32)))
    }

    struct Explanation: Encodable {
        let columns: IndexDifference
        let databasePages: DatabasePageDifference
    }

    func explain() throws -> Explanation {
        func read(_ name: String) throws -> (IndexStore, IndexDatabaseClone) {
            let directory = fixture.appending(path: name, directoryHint: .isDirectory)
            guard RealPath.of(directory.path) == directory.path else { throw BenchError("Invalid snapshot directory") }
            let storage = Self.storage(in: directory)
            let file = storage.url(IndexPersistence.cacheName)
            return try (IndexPersistence.load(from: file, storage: storage).0, IndexDatabaseClone(url: file, key: storage.databaseKey(for: file)))
        }
        let before = try read("before"), after = try read("after")
        return try Explanation(columns: IndexDifference(before: before.0, after: after.0),
                               databasePages: DatabasePageDifference(before: before.1, after: after.1))
    }

    func seed(surrounding: Int) throws {
        guard surrounding >= 0, surrounding < Int(Int32.max), !FileManager.default.fileExists(atPath: config.file.path) else {
            throw BenchError("Expected a fresh database and a valid surrounding index size")
        }
        let store = IndexStore(fileDetail: .searchableFiles)
        let rootID = store.write { $0.addRoot(path: root.path, mtime: 0) }
        IndexScanner(store: store, excluded: [], noiseFolders: []).scan([(rootID, root.path)], threads: 1)
        try store.write { columns in
            guard let cold = columns.lookup(root.appending(path: "surrounding").path) else { throw BenchError("Missing surrounding folder") }
            for start in stride(from: 0, to: surrounding, by: 4096) {
                var names: [UInt8] = [], items: [ScannedItem] = []
                for number in start..<min(start + 4096, surrounding) {
                    let name = "cold-\(number)".utf8
                    items.append(ScannedItem(nameOffset: names.count, nameLength: name.count, isDirectory: false, isPackage: false,
                                             isSymlink: false, isHidden: false, isMountPoint: false, size: 12, mtime: 1, allocatedSize: 4096))
                    names.append(contentsOf: name)
                }
                names.withUnsafeBytes { _ = columns.appendChildren(items, nameBuffer: $0, of: cold) }
            }
            guard !columns.capacityExceeded else { throw BenchError("Fixture exceeded the index capacity") }
            columns.aggregate()
        }
        try IndexPersistence.save(store, eventID: Self.startCursor, journal: Self.journal, excluded: [], to: config.file, storage: config.storage)
    }

    func startWorker() async throws -> (IndexWorker, IndexStore) {
        let stores = OSAllocatedUnfairLock(initialState: [IndexStore]())
        let worker = IndexWorker(saveInterval: .infinity, startEvents: { _, _ in true }, journal: { _ in Self.journal })
        worker.onStore = { store in stores.withLock { $0.append(store) } }
        await withCheckedContinuation { done in worker.start(config, importingPreviousIndex: false) { done.resume() } }
        guard let store = stores.withLock({ $0.count == 1 ? $0.first : nil }) else { throw BenchError("Could not start the benchmark worker") }
        worker.receive([.init(path: "", flags: UInt32(kFSEventStreamEventFlagHistoryDone), id: Self.startCursor)])
        await flush(worker)
        return (worker, store)
    }

    func persistCursor(_ cursor: UInt64, in store: IndexStore) throws {
        try IndexPersistence.save(store, eventID: cursor, journal: Self.journal, excluded: [], to: config.file, storage: config.storage)
    }

    func flush(_ worker: IndexWorker) async {
        await withCheckedContinuation { done in worker.saveWhenIdle { done.resume() } }
    }

    func fold() throws { try IndexPersistence.foldPendingChanges(in: config.file, storage: config.storage) }

    struct Item: Equatable { let fileSize: Int64?; let mtime: UInt32 }

    /// Check every live filename, size and indexed modification time against disk, plus the search result set.
    func verify(cursors: ClosedRange<UInt64>) throws -> (files: Int, cursor: UInt64) {
        let (store, header) = try IndexPersistence.load(from: config.file, storage: config.storage)
        guard cursors.contains(header.eventID), header.repair == nil, header.journal == Self.journal else {
            throw BenchError("Saved cursor \(header.eventID) outside expected range \(cursors), or incomplete history")
        }
        var disk: [String: Item] = [:]
        var indexed: [String: Item] = [:]
        for name in ["left", "right"] {
            let folder = root.appending(path: name)
            var pending = [folder]
            while let next = pending.popLast() {
                for item in try FileManager.default.contentsOfDirectory(at: next, includingPropertiesForKeys: nil) {
                    var info = stat()
                    guard lstat(item.path, &info) == 0 else { throw BenchError("Could not verify a fixture item") }
                    let type = info.st_mode & S_IFMT
                    guard type == S_IFDIR || type == S_IFREG else { throw BenchError("Unexpected fixture item") }
                    if type == S_IFDIR { pending.append(item) }
                    disk[item.path] = Item(fileSize: type == S_IFREG ? info.st_size : nil, mtime: UInt32(clamping: info.st_mtimespec.tv_sec))
                }
            }
            try store.read { columns in
                guard let id = columns.lookup(folder.path) else { throw BenchError("Indexed folder missing") }
                var parents = [id]
                while let parent = parents.popLast() {
                    for child in columns.children(of: parent) {
                        let directory = columns.isDirectory(child)
                        if directory { parents.append(child) }
                        indexed[columns.path(of: child)] = Item(fileSize: directory ? nil : columns.sizes[Int(child)].bytes, mtime: columns.mtime[Int(child)])
                    }
                }
            }
        }
        guard disk == indexed else { throw BenchError("Persisted names, sizes or timestamps differ from disk") }
        let hits = IndexSearch.run(.parse("benchitem"), in: store, limit: disk.count + 1).hits
        guard Set(hits.map(\.path)) == Set(disk.keys) else { throw BenchError("Persisted search results differ from disk") }
        return (disk.count, header.eventID)
    }
}
