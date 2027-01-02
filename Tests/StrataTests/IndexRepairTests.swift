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

    @Test func repairResumesAtTheFirstUnreadFolderAfterReachingTheReadBudget() async throws {
        let folders = ["a", "b", "c"]
        let tree = try TestTree([".state/"] + folders.map { $0 + "/kept" })
        let fixture = try await IndexWorkerFixture.start(tree)
        try tree.add(folders.map { $0 + "/new" })
        let store = fixture.store
        let seen = OSAllocatedUnfairLock(initialState: [String]())
        let reads = IndexFolderReads(readFolder: { path, items, names, buffer, stop in
            seen.withLock { $0.append(path) }
            return BulkDirectoryReader.readIndexedDirectory(path, items: &items, names: &names,
                                                            buffer: buffer, shouldStop: stop)
        }, batchBytes: 1)
        let reconciler = IndexReconciler(reads: reads, shouldStopRefresh: { false })
        var repair = IndexRepair(journal: ["journal"])
        var batches = 0
        while !repair.isFinished(entryCount: store.read({ $0.count })) {
            var pass = IndexRefreshPass()
            let batch = repair.batch(in: store, config: fixture.config)
            let next = reconciler.repair(batch, in: store, config: fixture.config, pass: &pass)
            try #require(next > repair.nextEntry)
            if batch.folders.count > 1 {
                #expect(next == Int(batch.folders[1].id))
                batches += 1
            }
            repair.advance(to: next, in: batch)
        }
        #expect(batches == folders.count - 1)
        let expected = [tree.root.path] + folders.map { tree.url($0).path }
        #expect(seen.withLock { $0.sorted() } == expected.sorted())
        for folder in folders {
            let path = tree.url(folder + "/new").path
            #expect(store.read { $0.lookup(path) } != nil)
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

    @Test(arguments: [false, true])
    func repeatedKernelDropsReachLaterFoldersThenRepairEarlierChanges(reopenDuringWait: Bool) async throws {
        let tree = try TestTree(".state/", "a/b/c/d/e/kept", "a/gone", "a/b/c/d/e/gone")
        let path = tree.root.path
        let paths = ["", "/a", "/a/b", "/a/b/c", "/a/b/c/d", "/a/b/c/d/e"].map { path + $0 }
        let reads = OSAllocatedUnfairLock(initialState: [String]())
        let drop = OSAllocatedUnfairLock(initialState: (@Sendable () -> Void)?.none)
        let reader: IndexWorker.DirectoryRead = { folder, items, names, buffer, stop in
            let report = reads.withLock { visited in
                let firstVisit = !visited.contains(folder)
                visited.append(folder)
                return firstVisit && (folder == paths[1] || folder == paths[3])
            }
            if report { drop.withLock { $0 }?() }
            return BulkDirectoryReader.readIndexedDirectory(folder, items: &items, names: &names,
                                                           buffer: buffer, shouldStop: stop)
        }
        let fixture = try await IndexWorkerFixture.start(tree, read: reader, startEvents: { _, _ in true },
                                                         capturingTimers: true)
        let kept = paths[5] + "/kept"
        let keptID = try #require(fixture.store.read { $0.lookup(kept) })
        drop.withLock { action in
            action = { [weak worker = fixture.worker] in
                worker?.receive([.lostEvents(under: path, id: FSEventsStream.currentEventID, byKernel: true)])
            }
        }
        fixture.worker.receive([.init(path: path, flags: FSEventStreamEventFlags(kFSEventStreamEventFlagRootChanged), id: 0)])

        func nextRecovery() async throws -> IndexWorkerFixture.Timer {
            try await fixture.poll { fixture.delays.contains(IndexLossRecovery.quietInterval) }
            return try #require(fixture.timers.withLock { timers in
                timers.firstIndex { $0.delay == IndexLossRecovery.quietInterval }.map { timers.remove(at: $0) }
            })
        }
        let first = try await nextRecovery()
        #expect(reads.withLock { $0 } == Array(paths.prefix(2)))
        fixture.clock.withLock { $0 += 10_000_000_000 }
        first.action()
        let second = try await nextRecovery()
        #expect(reads.withLock { $0 } == Array(paths.prefix(4)))
        #expect(IndexSearch.run(.parse("kept"), in: fixture.store, limit: 1).hits.first?.path == kept)
        try tree.add(["added/nested/new", "a/b/c/d/e/new"])
        for gone in ["a/gone", "a/b/c/d/e/gone"] { try FileManager.default.removeItem(at: tree.url(gone)) }

        let finishing: IndexWorkerFixture
        if reopenDuringWait {
            try await TestWork.run { fixture.worker.saveNow() }
            finishing = try await IndexWorkerFixture.start(tree, storage: fixture.config.storage, read: reader,
                                                            startEvents: { _, _ in true })
        } else {
            fixture.clock.withLock { $0 += 10_000_000_000 }
            second.action()
            finishing = fixture
        }
        try await finishing.waitForRepair()
        #expect(reads.withLock { $0 } == paths + paths.prefix(4) + [path + "/added", path + "/added/nested"])
        let (saved, header) = try IndexPersistence.load(from: finishing.config.file, storage: finishing.config.storage)
        #expect(finishing.storeCount == 1 && header.repair == nil)
        #expect(saved.read { $0.lookup(kept) } == keptID)
        #expect(IndexSearch.run(.parse("gone"), in: saved, limit: 5).hits.isEmpty)
        let found = IndexSearch.run(.parse("new"), in: saved, limit: 5).hits.map(\.path)
        #expect(Set(found) == [path + "/added/nested/new", paths[5] + "/new"])
    }

    @Test func aGrowingIndexWrapsAndCheckpointsEachPhaseAcrossFurtherLoss() throws {
        struct OlderRepair: Codable { let journal: [String]; let nextEntry: Int }
        let encoder = JSONEncoder(), decoder = JSONDecoder()
        let legacy = try encoder.encode(OlderRepair(journal: ["journal"], nextEntry: 3))
        var progress = try decoder.decode(IndexRepair.self, from: legacy)
        var order: [Int] = []
        var count = 8
        func gap() { progress = progress.coveringNewGap(entryCount: count) }
        func step() throws {
            order.append(progress.nextEntry)
            let next = progress.nextEntry + 1
            progress.advance(to: next, in: .init(end: next))
            let data = try encoder.encode(progress)
            let restored = try decoder.decode(IndexRepair.self, from: data)
            #expect(restored == progress && restored.isValid(entryCount: count))
            progress = restored
        }
        gap()
        try step()
        count = 10
        gap()
        #expect(try decoder.decode(OlderRepair.self, from: encoder.encode(progress)).nextEntry == 0)
        for _ in 0..<4 { try step() }
        #expect(progress.nextEntry == 0)
        try step()
        count = 11
        gap() // Another gap during the prefix owes a fresh visit to entry zero.
        for _ in 0..<11 { try step() }
        #expect(order == [3, 4, 5, 6, 7, 0] + Array(1..<11) + [0])
        #expect(progress.isFinished(entryCount: count))
        #expect(try decoder.decode(OlderRepair.self, from: encoder.encode(progress)).nextEntry == count)
    }

    @Test func aCheckpointDuringRepairReclaimsDeletedRowsAndResumesAtTheNextFolder() async throws {
        let tree = try TestTree(".state/", "kept/folder/first")
        let root = tree.root.path
        let reached = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let fixture = try await IndexWorkerFixture.start(tree, read: { path, items, names, buffer, stop in
            if path == root {
                reached.signal()
                guard release.wait(timeout: .now() + 15) == .success else { return ETIMEDOUT }
            }
            return BulkDirectoryReader.readIndexedDirectory(path, items: &items, names: &names, buffer: buffer, shouldStop: stop)
        }, scan: { path, items, names, buffer, stop in
            // The first batch ends among these old files. All disappear in the repair's first listing.
            if path == root {
                for i in 0..<IndexWorker.minimumDeletedForCompaction {
                    let name = "gone-\(i)".utf8
                    items.append(ScannedItem(nameOffset: names.count, nameLength: name.count, isDirectory: false,
                                             isPackage: false, isSymlink: false, isHidden: false, isMountPoint: false,
                                             size: 1, mtime: 1, allocatedSize: 1))
                    names.append(contentsOf: name)
                }
            }
            return BulkDirectoryReader.readIndexedDirectory(path, items: &items, names: &names, buffer: buffer, shouldStop: stop)
        })
        try tree.add(["kept/folder/later"])
        let flags = FSEventStreamEventFlags(kFSEventStreamEventFlagRootChanged)
        fixture.worker.receive([.init(path: root, flags: flags, id: 0)])
        try #require(try await TestWork.run { reached.wait(timeout: .now() + 15) == .success })
        let config = fixture.config
        let checkpoint: (IndexStore, IndexPersistence.Header) = try await withCheckedThrowingContinuation { done in
            fixture.worker.saveWhenIdle {
                done.resume(with: Result { try IndexPersistence.load(from: config.file, storage: config.storage) })
            }
            release.signal()
        }
        #expect(checkpoint.1.repair?.nextEntry == 1)
        #expect(checkpoint.0.read { $0.deletedCount() == 0 && $0.lookup(root + "/kept/folder/first") != nil })
        try await fixture.waitForRepair()
        #expect(fixture.storeCount == 2)
        let (reopened, finished) = try IndexPersistence.load(from: config.file, storage: config.storage)
        #expect(finished.repair == nil)
        #expect(reopened.read { $0.lookup(root + "/kept/folder/later") != nil && $0.sizes[0].files == 2 })
    }

    @Test func compactionKeepsTheRemainingOrderAcrossEveryGapAndDeletionInASmallIndex() throws {
        let end = 6
        let count = end + 1  // A new tail arrived during repair.
        func visits(_ repair: IndexRepair, count: Int) throws -> [Int] {
            var progress = repair
            var order: [Int] = []
            while !progress.isFinished(entryCount: count) {
                guard progress.isValid(entryCount: count), order.count < count else {
                    throw InvalidRepairOrder()
                }
                order.append(progress.nextEntry)
                let next = progress.nextEntry + 1
                progress.advance(to: next, in: .init(end: next))
            }
            return order
        }
        for start in 0..<end {
            var repair = IndexRepair(journal: ["journal"], nextEntry: start).coveringNewGap(entryCount: end)
            for _ in 0...count {
                let pending = try visits(repair, count: count)
                for mask in 0..<(1 << count) {
                    let retained = (0..<count).filter { mask & (1 << $0) != 0 }
                    let mapped = repair.remapped { cursor in retained.prefix { $0 < cursor }.count }
                    let remaining = try visits(mapped, count: retained.count)
                    let expected = pending.filter(retained.contains)
                    #expect(remaining.map { retained[$0] } == expected)
                }
                guard !repair.isFinished(entryCount: count) else { break }
                let next = repair.nextEntry + 1
                repair.advance(to: next, in: .init(end: next))
            }
        }
    }

    private struct InvalidRepairOrder: Error {}

    @Test func compactionKeepsDeferredChildrenWhenRepairWrapsToAnUnreadAncestor() throws {
        var repair = IndexRepair(journal: ["journal"], nextEntry: 3).coveringNewGap(entryCount: 8)
        repair.advance(to: 6, in: .init(end: 6, firstDeferred: 4))
        let kept = [0, 2, 4, 5, 6, 8]
        var mapped = repair.remapped { cursor in kept.prefix { $0 < cursor }.count }
        try #require(mapped.isValid(entryCount: kept.count))
        #expect(mapped.nextEntry == 4)
        mapped.advance(to: 5, in: .init(end: 5))
        #expect(mapped.nextEntry == 0)
        mapped.advance(to: 2, in: .init(end: 2))
        #expect(mapped.nextEntry == 2)
        #expect(kept[mapped.nextEntry] == 4)
        mapped.advance(to: kept.count, in: .init(end: kept.count))
        #expect(mapped.isFinished(entryCount: kept.count))
    }

    @Test func wrappingRechecksDescendantsOfAnEarlierFolderThatBecomesReadable() async throws {
        let tree = try TestTree(".state/", "folder/inner/deep/gone")
        let seed = try await IndexWorkerFixture.start(tree)
        let folder = try #require(seed.store.read { $0.lookup(tree.url("folder").path) })
        let inner = try #require(seed.store.read { $0.lookup(tree.url("folder/inner").path) })
        seed.store.write { columns in
            columns.flags[Int(folder)] |= IndexStore.Flag.unreadDirectory
            columns.refreshAllocationKnown(from: folder)
        }
        let progress = IndexRepair(journal: ["journal"], nextEntry: Int(inner))
            .coveringNewGap(entryCount: seed.store.read { $0.count })
        try IndexPersistence.save(seed.store, eventID: seed.eventID, excluded: seed.config.excluded.sorted(),
                                  to: seed.config.file, storage: seed.config.storage, repair: progress)
        try FileManager.default.removeItem(at: tree.url("folder/inner/deep/gone"))
        try tree.add(["folder/inner/deep/new"])
        let reads = OSAllocatedUnfairLock(initialState: [String]())
        let next = try await IndexWorkerFixture.start(tree, storage: seed.config.storage, read: { path, items, names, buffer, stop in
            reads.withLock { $0.append(path) }
            return BulkDirectoryReader.readIndexedDirectory(path, items: &items, names: &names, buffer: buffer, shouldStop: stop)
        }, startEvents: { _, _ in true })
        try await next.waitForRepair()
        #expect(reads.withLock { $0 } == ["", "/folder", "/folder/inner", "/folder/inner/deep"].map { tree.root.path + $0 })
        #expect(next.store.read { $0.lookup(tree.url("folder/inner/deep/new").path) } != nil)
        #expect(next.store.read { $0.lookup(tree.url("folder/inner/deep/gone").path) } == nil)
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
        let decoder = JSONDecoder()
        for (start, end, cursor, afterPrefix) in [(0, count, 0, count), (2, 1, 0, 1),
                                                 (1, count + 1, 1, count), (1, count, count, count),
                                                 (1, count, -1, count), (1, count, 0, Int.max),
                                                 (1, count, 1, 1)] {
            let data = try JSONSerialization.data(withJSONObject: [
                "journal": ["journal"], "nextEntry": 0,
                "sweep": ["start": start, "end": end, "cursor": cursor, "afterPrefix": afterPrefix]
            ])
            let invalid = try decoder.decode(IndexRepair.self, from: data)
            try IndexPersistence.save(fixture.store, eventID: 1, excluded: [], to: file, storage: storage, repair: invalid)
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
