import CoreServices
import Darwin
import Foundation
import Testing
import os
@testable import StrataIndex

struct IndexRepairTests {
    /// Accounting is per process. Isolate both runs from other tests and their background saves.
    @Test func aProjectReplayHasBoundedDiskWritesAsTheSurroundingIndexGrows() async {
        let run = await #expect(processExitsWith: .success, observing: [\.standardOutputContent]) {
            for entries in [12_000, 120_000] {
                try await Self.checkProjectReplay(surroundingEntries: entries)
            }
        }
        if let run { print(String(decoding: run.standardOutputContent, as: UTF8.self)) }
    }

    private static func checkProjectReplay(surroundingEntries: Int) async throws {
        let tree = try TestTree(".state/", "other/", "project/old-projectneedle.swift", "project/stable.swift")
        let first = try await IndexWorkerFixture.start(tree)
        let other = try #require(first.store.read { $0.lookup(tree.url("other").path) })
        first.store.write { columns in
            var names: [UInt8] = [], files: [ScannedItem] = []
            for n in 0..<surroundingEntries {
                let name = "unrelated-\(n).swift".utf8
                files.append(ScannedItem(nameOffset: names.count, nameLength: name.count, isDirectory: false,
                                         isPackage: false, isSymlink: false, isHidden: false, isMountPoint: false,
                                         size: 12, mtime: 1, allocatedSize: 4096))
                names.append(contentsOf: name)
            }
            names.withUnsafeBytes { _ = columns.appendChildren(files, nameBuffer: $0, of: other) }
            columns.aggregate()
        }
        try IndexPersistence.save(first.store, eventID: first.eventID, journal: ["journal"],
                                  excluded: first.config.excluded.sorted(), to: first.config.file, storage: first.config.storage)
        let reads = OSAllocatedUnfairLock(initialState: [String]())
        let fixture = try await IndexWorkerFixture.start(tree, storage: first.config.storage, read: { path, items, names, buffer, stop in
            reads.withLock { $0.append(path) }
            return BulkDirectoryReader.read(path, items: &items, names: &names, buffer: buffer, shouldStop: stop)
        }, startEvents: { _, _ in true })
        let stable = tree.url("project/stable.swift").path
        let stableID = try #require(fixture.store.read { $0.lookup(stable) })
        let folder = tree.url("project").path
        let excluded = tree.url(".state/transient").path
        let added = tree.url("project/new-projectneedle.swift")
        try FileManager.default.moveItem(at: tree.url("project/old-projectneedle.swift"), to: added)
        let before = try writes()
        let start = fixture.eventID
        for batch in 0..<288 {
            let base = start + UInt64(batch * 1000)
            fixture.worker.receive((1...1000).map { .change($0.isMultiple(of: 8) ? excluded : folder, id: base + UInt64($0)) })
        }
        fixture.worker.receive([.historyDone(id: start + 288_001)])
        await fixture.checkpoint(force: true)
        let after = try writes()
        let logical = after.ri_logical_writes - before.ri_logical_writes
        let physical = after.ri_diskio_byteswritten - before.ri_diskio_byteswritten
        print("project replay, entries=\(surroundingEntries), logical bytes=\(logical), physical bytes=\(physical)")
        let budget = 2 * 1024 * 1024
        try #require(logical < budget && physical < budget)
        try #require(reads.withLock { $0 } == [folder])
        try #require(fixture.storeCount == 1)
        let (saved, header) = try IndexPersistence.load(from: fixture.config.file, storage: fixture.config.storage)
        try #require(header.eventID == start + 288_001 && header.repair == nil)
        for store in [fixture.store, saved] {
            try #require(store.read { $0.lookup(stable) } == stableID)
            let hits = IndexSearch.run(.parse("projectneedle"), in: store, limit: 10).hits
            try #require(hits.map(\.path) == [added.path])
        }
    }

    private static func writes() throws -> rusage_info_v4 {
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
            }
        }
        guard result == 0 else { throw POSIXError(.EIO) }
        return info
    }

    @Test func anInvalidSavedRepairCursorIsRejectedBeforeItCanIndexAColumn() async throws {
        let tree = try TestTree(".state/", "kept")
        let fixture = try await IndexWorkerFixture.start(tree)
        let file = fixture.config.file, storage = fixture.config.storage
        let count = fixture.store.read { $0.count }
        for cursor in [-1, count + 1, Int.max] {
            let repair = IndexRepair(journal: ["journal"], nextEntry: cursor)
            try IndexPersistence.save(fixture.store, eventID: 1, excluded: [], to: file, storage: storage, repair: repair)
            #expect(throws: IndexDatabase.Failure.self) { try IndexPersistence.load(from: file, storage: storage) }
        }
        let end = IndexRepair(journal: ["journal"], nextEntry: count)
        try IndexPersistence.save(fixture.store, eventID: 1, excluded: [], to: file, storage: storage, repair: end)
        #expect(try IndexPersistence.load(from: file, storage: storage).1.repair == end)
    }

    @Test func anOlderIndexWithARetiredRootMakesItSearchableAgainInPlace() async throws {
        let tree = try TestTree(".state/", "folder/kept")
        let fixture = try await IndexWorkerFixture.start(tree)
        let root = try #require(fixture.store.read { $0.roots.first?.id })
        fixture.store.write { $0.remove(root) }
        try IndexPersistence.save(fixture.store, eventID: fixture.eventID, journal: ["journal"],
                                  excluded: fixture.config.excluded.sorted(), to: fixture.config.file, storage: fixture.config.storage)
        let scans = OSAllocatedUnfairLock(initialState: 0)
        let next = try await IndexWorkerFixture.start(tree, storage: fixture.config.storage, scan: { _, _, _, _, _ in
            scans.withLock { $0 += 1 }
            return EIO
        })
        try await next.waitForRepair()
        #expect(scans.withLock { $0 } == 0 && next.storeCount == 1)
        let (saved, _) = try IndexPersistence.load(from: next.config.file, storage: next.config.storage)
        #expect(saved.read { $0.lookup(tree.root.path) } == root)
        #expect(saved.read { $0.lookup(tree.url("folder/kept").path) } != nil)
    }

    @Test func aResumedRepairNeverReadsThroughAnAncestorReplacedWithALink() async throws {
        let tree = try TestTree(".state/target/inner/private.txt", "project/inner/original.txt")
        let fixture = try await IndexWorkerFixture.start(tree)
        let inner = tree.url("project/inner").path
        let cursor = try #require(fixture.store.read { $0.lookup(inner) })
        let repair = IndexRepair(journal: ["journal"], nextEntry: Int(cursor))
        try IndexPersistence.save(fixture.store, eventID: fixture.eventID, excluded: fixture.config.excluded.sorted(),
                                  to: fixture.config.file, storage: fixture.config.storage, repair: repair)
        try FileManager.default.removeItem(at: tree.url("project"))
        try FileManager.default.createSymbolicLink(at: tree.url("project"), withDestinationURL: tree.url(".state/target"))
        let resumed = try await IndexWorkerFixture.start(tree, storage: fixture.config.storage, startEvents: { _, _ in true })
        try await resumed.waitForRepair()
        #expect(resumed.store.read { $0.lookup(inner + "/private.txt") } == nil)
        #expect(tree.text(".state/target/inner/private.txt") == ".state/target/inner/private.txt")
    }

    @Test func anUnreadDirectoryKeepsItsChildrenAndSkipsDescendantsDuringRepair() async throws {
        let tree = try TestTree(".state/", "restricted/inner/file", "sibling/kept")
        let initial = try await IndexWorkerFixture.start(tree)
        let restricted = tree.url("restricted").path
        let child = tree.url("restricted/inner/file").path
        let id = try #require(initial.store.read { $0.lookup(child) })
        let reads = OSAllocatedUnfairLock(initialState: [String]())
        try tree.add(["sibling/new"])
        let worker = try await IndexWorkerFixture.start(tree, storage: initial.config.storage, read: { path, items, names, buffer, stop in
            reads.withLock { $0.append(path) }
            if path == restricted { return EACCES }
            return BulkDirectoryReader.read(path, items: &items, names: &names, buffer: buffer, shouldStop: stop)
        }, startEvents: { _, _ in true }, journal: { _ in ["replacement"] })
        try await worker.waitForRepair()
        #expect(reads.withLock { !$0.contains(restricted + "/inner") })
        #expect(worker.store.read { $0.lookup(child) } == id)
        #expect(worker.store.read { $0.lookup(tree.url("sibling/new").path) } != nil)
        let folder = try #require(worker.store.read { $0.lookup(restricted) })
        #expect(worker.store.read { $0.allocatedSize(folder) } == nil)
    }

    @Test func retirementCancelsRepairAndReleasesItsWorkerAndStore() async throws {
        let tree = try TestTree(".state/", "project/deep/kept")
        weak var retiredWorker: IndexWorker?
        weak var retiredStore: IndexStore?
        do {
            let entered = DispatchSemaphore(value: 0)
            let released = OSAllocatedUnfairLock(initialState: false)
            defer { released.withLock { $0 = true } }
            let project = tree.url("project").path
            let fixture = try await IndexWorkerFixture.start(tree, read: { path, items, names, buffer, stop in
                if path == project {
                    entered.signal()
                    while !stop(), !released.withLock({ $0 }) { Thread.sleep(forTimeInterval: 0.01) }
                    return ECANCELED
                }
                return BulkDirectoryReader.read(path, items: &items, names: &names, buffer: buffer, shouldStop: stop)
            })
            retiredWorker = fixture.worker
            retiredStore = fixture.store
            fixture.worker.receive([.init(path: tree.root.path,
                                          flags: FSEventStreamEventFlags(kFSEventStreamEventFlagRootChanged), id: 0)])
            let started = try await TestWork.run { entered.wait(timeout: .now() + 10) == .success }
            try #require(started)
            await withCheckedContinuation { done in fixture.worker.retire(removing: fixture.config.file) { done.resume() } }
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while retiredWorker != nil || retiredStore != nil {
            try #require(ContinuousClock.now < deadline, "Repair retained a retired worker or its index")
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(!FileManager.default.fileExists(atPath: tree.url(".state/index.sealed").path))
        #expect(tree.text("project/deep/kept") == "project/deep/kept")
    }

    @Test func quittingDuringKernelLossRepairResumesFromItsSavedDirectory() async throws {
        let tree = try TestTree(".state/", "outer/inner/kept.txt", "outer/inner/gone.txt")
        let entered = DispatchSemaphore(value: 0)
        let released = OSAllocatedUnfairLock(initialState: false)
        defer { released.withLock { $0 = true } }
        let inner = tree.url("outer/inner").path
        let fixture = try await IndexWorkerFixture.start(tree, read: { path, items, names, buffer, stop in
            if path == inner {
                entered.signal()
                while !stop(), !released.withLock({ $0 }) { Thread.sleep(forTimeInterval: 0.01) }
                return ECANCELED
            }
            return BulkDirectoryReader.read(path, items: &items, names: &names, buffer: buffer, shouldStop: stop)
        }, startEvents: { _, _ in true }, capturingTimers: true)
        let kept = tree.url("outer/inner/kept.txt").path
        let id = try #require(fixture.store.read { $0.lookup(kept) })
        try FileManager.default.removeItem(at: tree.url("outer/inner/gone.txt"))
        try tree.add(["outer/inner/nested/new.txt"])
        fixture.worker.receive([.lostEvents(under: tree.root.path, id: fixture.eventID + 10, byKernel: true)])
        await fixture.checkpoint()
        fixture.clock.withLock { $0 += 10_000_000_000 }
        let recover = try #require(fixture.timers.withLock { $0.first?.action })
        recover()
        let started = try await TestWork.run { entered.wait(timeout: .now() + 10) == .success }
        try #require(started)
        #expect(IndexSearch.run(.parse("kept.txt"), in: fixture.store, limit: 1).hits.first?.path == kept)
        try await TestWork.run { fixture.worker.saveNow() }
        let (_, header) = try IndexPersistence.load(from: fixture.config.file, storage: fixture.config.storage)
        let progress = try #require(header.repair)
        #expect(progress.nextEntry > 0)
        let reads = OSAllocatedUnfairLock(initialState: [String]())
        let next = try await IndexWorkerFixture.start(tree, storage: fixture.config.storage, read: { path, items, names, buffer, stop in
            reads.withLock { $0.append(path) }
            return BulkDirectoryReader.read(path, items: &items, names: &names, buffer: buffer, shouldStop: stop)
        }, startEvents: { _, _ in true })
        try await next.waitForRepair()
        #expect(!reads.withLock { $0 }.contains(tree.root.path))
        #expect(next.storeCount == 1 && next.store.read { $0.lookup(kept) } == id)
        #expect(next.store.read { $0.lookup(tree.url("outer/inner/gone.txt").path) } == nil)
        #expect(next.store.read { $0.lookup(tree.url("outer/inner/nested/new.txt").path) } != nil)
    }
}
