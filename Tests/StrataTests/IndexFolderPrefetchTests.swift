import Foundation
import Testing
import os
@testable import StrataIndex

struct IndexFolderPrefetchTests {
    private func folders(_ paths: [String], in store: IndexStore) throws -> [IndexRefreshPass.Folder] {
        try paths.map { path in
            let id = try #require(store.read { $0.lookup(path) })
            return (id, path)
        }
    }

    @Test func aCancelledSiblingStopsNewReadsButAllowsInflightWorkToFinish() throws {
        var batch = IndexFolderPrefetch.State([(1, "/active"), (2, "/interrupted"), (3, "/pending")])
        let active = batch.take()
        let interrupted = batch.take()
        let first = try #require(active)
        let second = try #require(interrupted)
        batch.finish(second, with: .init(error: ECANCELED, listing: nil))
        let pending = batch.take()
        #expect(pending == nil)
        #expect(!batch.shouldStopActiveRead)

        let contents = try #require(IndexFolderListing(items: [], names: [], path: first.path, summarizing: false))
        batch.finish(first, with: .init(error: 0, listing: contents))
        let result = batch.result()
        #expect(result.cancelled)
        #expect(result.byID[1]?.listing != nil)
        #expect(result.byID[2]?.error == ECANCELED)
        #expect(result.byID[3]?.error == ECANCELED)
    }

    @Test func eachParallelReaderStopsAfterOneOversizedListingWithoutCancellingTheRest() async throws {
        let names = (0..<8).map { "p/folder-\($0)" }
        let tree = try TestTree([".state/"] + names.map { $0 + "/old" })
        let fixture = try await IndexWorkerFixture.start(tree)
        let candidates = try folders(names.map { tree.url($0).path }, in: fixture.store)
        let readers = 2
        let batch = IndexFolderPrefetch(candidates, in: fixture.store, reads: IndexFolderReads(batchBytes: 1),
                                        workers: readers, shouldStop: { false })
        let result = try await TestWork.run { batch.wait() }
        #expect(!result.cancelled)
        #expect(Set(result.byID.keys) == Set(candidates.prefix(readers).map(\.id)))
        #expect(result.byID.values.allSatisfy { $0.error == 0 && $0.listing?.items.count == 1 })
    }

    @Test func recursiveRefreshVisitsAllRemainingSiblingsAndNewChildrenExactlyOnce() async throws {
        let names = (0..<12).map { "p/folder-\($0)" } + ["p/node_modules"]
        let tree = try TestTree([".state/"] + names.map { $0 + "/old" })
        let fixture = try await IndexWorkerFixture.start(tree)
        try tree.add(names.map { $0 + "/sub/new" })
        let parent = tree.url("p").path
        let id = try #require(fixture.store.read { $0.lookup(parent) })
        let visits = OSAllocatedUnfairLock(initialState: [String]())
        let reads = IndexFolderReads(readFolder: { path, items, names, buffer, stop in
            visits.withLock { $0.append(path) }
            return BulkDirectoryReader.readIndexedDirectory(path, items: &items, names: &names,
                                                            buffer: buffer, shouldStop: stop)
        }, batchBytes: 1)
        let reconciler = IndexReconciler(reads: reads, shouldStopRefresh: { false })
        let changed = try await TestWork.run {
            var pass = IndexRefreshPass()
            return reconciler.refreshFolder(id, parent, deep: true, in: fixture.store, config: fixture.config,
                                            pass: &pass) && !pass.interrupted
        }
        let expected = [parent] + names.flatMap { [tree.url($0).path, tree.url($0 + "/sub").path] }
        #expect(changed)
        #expect(visits.withLock { $0.sorted() } == expected.sorted())
        #expect(fixture.store.read { $0.sizes[Int(id)].files } == UInt32(names.count * 2))
        let file = tree.url("p/node_modules/sub/new").path
        #expect(fixture.store.read { $0.lookup(file) } == nil)
    }

    @Test func cancellingAPrefetchReleasesTheCallerAndLeavesOtherReadsAlone() async throws {
        let tree = try TestTree(".state/", "held/a", "other/b")
        let fixture = try await IndexWorkerFixture.start(tree)
        let held = tree.url("held").path, other = tree.url("other").path
        let candidates = try folders([held, other], in: fixture.store)
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let reads = IndexFolderReads(readFolder: { path, items, names, buffer, stop in
            if path == held {
                entered.signal()
                _ = release.wait(timeout: .now() + 60)
            }
            return BulkDirectoryReader.readIndexedDirectory(path, items: &items, names: &names,
                                                            buffer: buffer, shouldStop: stop)
        }, stopGrace: 0)
        let batch = IndexFolderPrefetch(candidates, in: fixture.store, reads: reads, workers: 1, shouldStop: { false })
        try #require(try await TestWork.run { entered.wait(timeout: .now() + 10) == .success })
        let result = try await TestWork.run {
            batch.cancelAndWait()
            return batch.wait()
        }
        #expect(result.cancelled && result.byID.count == 2)
        #expect(result.byID.values.allSatisfy { $0.error == ECANCELED && $0.listing == nil })
        let answer = try await TestWork.run { reads.readFolder(other, shouldStop: { false }) }
        #expect(answer.status == 0 && answer.items.count == 1)
    }
}
