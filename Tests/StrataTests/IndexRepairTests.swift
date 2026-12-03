import CoreServices
import Foundation
import Testing
import os
import StrataArchives
@testable import StrataIndex

private final class IndexTestBundle: NSObject {}

struct IndexRepairTests {
    @Test func aProjectReplayHasBoundedDiskWritesAsTheSurroundingIndexGrows() async throws {
        let products = Bundle(for: IndexTestBundle.self).bundleURL.deletingLastPathComponent()
        let check = products.appending(path: "StrataIndexReplayCheck")
        let result = try await ProcessRunner.run(check.path, [], timeout: 120)
        let output = String(decoding: result.output, as: UTF8.self)
        print(output)
        #expect(result.status == 0 && !result.timedOut && !result.truncated && !result.failed, "\(output)")
    }

    @Test func sustainedRepositoryChangesStayWithinBudgetAndSurviveAnAbruptExit() async throws {
        let tree = try TestTree("sustained/")
        let products = Bundle(for: IndexTestBundle.self).bundleURL.deletingLastPathComponent()
        let check = products.appending(path: "StrataIndexReplayCheck")
        for mode in ["--sustained-seed", "--sustained-writer", "--sustained-reopen"] {
            let result = try await ProcessRunner.run(check.path, [mode, tree.url("sustained").path], timeout: 180)
            let output = String(decoding: result.output, as: UTF8.self)
            print(output)
            try #require(result.status == 0 && !result.timedOut && !result.truncated && !result.failed, "\(output)")
        }
    }

    @Test func backgroundIndexingBoundsItsReadersAndRecoveryYieldsBetweenDirectoryBatches() async throws {
        let tree = try TestTree()
        try tree.add([".state/"] + (0..<160).map { "project/folder-\($0)/kept" })
        let scanThreads = OSAllocatedUnfairLock(initialState: Set<UInt64>())
        let repairThreads = OSAllocatedUnfairLock(initialState: Set<UInt64>())
        let priorities = OSAllocatedUnfairLock(initialState: Set<UInt32>())
        func reader(recording threads: OSAllocatedUnfairLock<Set<UInt64>>) -> IndexWorker.DirectoryRead {
            { path, items, names, buffer, stop in
                threads.withLock { ids in
                    var id: UInt64 = 0
                    pthread_threadid_np(nil, &id)
                    ids.insert(id)
                }
                priorities.withLock { _ = $0.insert(qos_class_self().rawValue) }
                return BulkDirectoryReader.readIndexedDirectory(path, items: &items, names: &names,
                                                               buffer: buffer, shouldStop: stop)
            }
        }
        let fixture = try await IndexWorkerFixture.start(tree, read: reader(recording: repairThreads),
                                                         scan: reader(recording: scanThreads))
        let file = tree.url("project/folder-159/new")
        try Data().write(to: file)
        fixture.worker.receive([.init(path: tree.root.path,
                                      flags: FSEventStreamEventFlags(kFSEventStreamEventFlagRootChanged), id: 0)])
        await fixture.checkpoint()
        try await fixture.waitForRepair()
        #expect(fixture.store.read { $0.lookup(file.path) } != nil)
        #expect((1...2).contains(scanThreads.withLock { $0.count }))
        #expect(repairThreads.withLock { $0.count } == 1)
        #expect(priorities.withLock { $0 } == [QOS_CLASS_UTILITY.rawValue])

        let empty = IndexRepair.Batch(end: 0)
        let directories = IndexRepair.Batch(folders: [(0, tree.root.path)], end: 1)
        #expect(empty.pause(afterNanoseconds: 50_000_000) == 0)
        #expect(directories.pause(afterNanoseconds: 5_000_000) == 0.005)
        #expect(directories.pause(afterNanoseconds: 500_000_000) == 0.05)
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
