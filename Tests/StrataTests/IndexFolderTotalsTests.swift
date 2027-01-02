import CoreServices
import CryptoKit
import Foundation
import Testing
import os
@testable import StrataIndex
@testable import StrataModel
@testable import StrataSearch

struct IndexFolderTotalsTests {
    private struct Totals: Equatable {
        let bytes: Int64
        let files: UInt32
        let allocated: Int64?
    }

    private func totals(_ store: IndexStore, _ path: String) throws -> Totals {
        let id = try #require(store.read { $0.lookup(path) })
        return store.read { Totals(bytes: $0.sizes[Int(id)].bytes, files: $0.sizes[Int(id)].files, allocated: $0.allocatedSize(id)) }
    }

    private func afterQuiet(_ fixture: IndexWorkerFixture, file: String, sequence: UInt64) async {
        let flags = FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsFile | kFSEventStreamEventFlagItemModified)
        fixture.worker.receive([.init(path: file, flags: flags, id: fixture.eventID + sequence)])
        await fixture.checkpoint()
        fixture.clock.withLock { $0 += 31_000_000_000 }
        await fixture.checkpoint()
    }

    @Test func onlyFoldersExcludedFromOrdinarySearchOmitFilesAndAllLevelsKeepTheirTotals() async throws {
        let summarized = ["js/node_modules/pkg", ".cache/compiler", "Library/Caches/tool", "swift/.build/arm64",
                          "rust/target/release", "server/bin/net", "web/dist/assets", "gradle/build/classes",
                          "Library/Mobile Documents", ".git/objects", ".Trash", "Tool.app/Contents", "Tool.app"]
        let ordinary = ["target", "build", "server/binary", "node_modules-copy", "Tool.xcodeproj", ".hidden"]
        let markers = ["rust/Cargo.toml", "server/Demo.csproj", "web/package.json", "gradle/build.gradle.kts"]
        let tree = try TestTree([".state/"] + markers + (summarized + ordinary).map { $0 + "/file.dat" })
        let fixture = try await IndexWorkerFixture.start(tree, noise: [tree.url("Library").path])
        let saved = try IndexPersistence.load(from: fixture.config.file, storage: fixture.config.storage).0
        for store in [fixture.store, saved, saved.read({ $0.compacted() })] {
            for path in summarized + ordinary {
                let folder = try #require(store.read { $0.lookup(tree.url(path).path) })
                let file = path + "/file.dat"
                #expect(store.read { $0.summarizesFiles(in: folder) } == summarized.contains(path))
                #expect(store.read { $0.lookup(tree.url(file).path) != nil } == ordinary.contains(path))
                let value = try totals(store, tree.url(path).path)
                let child = path == "Tool.app" ? "Tool.app/Contents/file.dat".utf8.count : 0
                #expect(value.bytes == file.utf8.count + child && value.files == (child > 0 ? 2 : 1))
                #expect(value.allocated != nil)
            }
            let root = try totals(store, tree.root.path)
            #expect(root.files == summarized.count + ordinary.count + markers.count)
            #expect(try totals(store, tree.url("rust/target").path) == totals(store, tree.url("rust/target/release").path))
        }
    }

    @Test func namedEventsRelistOnlyTheirParentAndPreserveUnchangedSubtreesAndUnknownAllocations() async throws {
        let tree = try TestTree(".state/", "node_modules/a.js", "node_modules/nested/b.js")
        let folder = tree.url("node_modules").path
        let nested = tree.url("node_modules/nested").path
        let reads = OSAllocatedUnfairLock(initialState: [String]())
        let singles = OSAllocatedUnfairLock(initialState: 0)
        let unread = OSAllocatedUnfairLock(initialState: Set([folder, nested]))
        let read: IndexWorker.DirectoryRead = { path, items, names, buffer, stop in
            reads.withLock { $0.append(path) }
            let status = BulkDirectoryReader.readIndexedDirectory(path, items: &items, names: &names, buffer: buffer, shouldStop: stop)
            let unknown = unread.withLock { $0.contains(path) }
            for i in items.indices where !items[i].isDirectory { items[i].allocatedSize = unknown ? nil : 128 }
            return status
        }
        let singleRead: IndexWorker.ItemRead = { _, _, _ in
            singles.withLock { $0 += 1 }
            return ENOENT
        }
        let fixture = try await IndexWorkerFixture.start(tree, read: read, scan: read, item: singleRead)
        let original = try totals(fixture.store, folder)
        #expect(original.allocated == nil && original.files == 2)
        let reopened = try await IndexWorkerFixture.start(tree, storage: fixture.config.storage, read: read, scan: read, item: singleRead)
        reads.withLock { $0.removeAll() }
        _ = unread.withLock { $0.remove(nested) }
        try Data("new".utf8).write(to: tree.url("node_modules/nested/b.js"))
        await afterQuiet(reopened, file: nested + "/b.js", sequence: 10)
        #expect(reads.withLock { $0 } == [nested])
        #expect(try totals(reopened.store, nested) == Totals(bytes: 3, files: 1, allocated: 128))
        #expect(try totals(reopened.store, folder).allocated == nil)
        _ = unread.withLock { $0.remove(folder) }
        try tree.add(["node_modules/c.js"])
        await afterQuiet(reopened, file: folder + "/c.js", sequence: 20)
        let expected = Totals(bytes: Int64(3 + 2 * "node_modules/a.js".utf8.count), files: 3, allocated: 384)
        #expect(try totals(reopened.store, folder) == expected)
        #expect(reads.withLock { $0 } == [nested, folder])
        #expect(singles.withLock { $0 } == 0)
        #expect(reopened.store.read { $0.deletedCount() } == 0)
        let saved = try IndexPersistence.load(from: reopened.config.file, storage: reopened.config.storage).0
        #expect(try totals(saved, folder) == expected)
        #expect(try totals(saved, tree.root.path).bytes == expected.bytes)
    }

    @Test func exclusionClearsEvenAFileOnlySummaryThenRestoresItExactlyOnce() async throws {
        let tree = try TestTree(".state/", ".cache/one", ".cache/two", "kept")
        let fixture = try await IndexWorkerFixture.start(tree)
        let folder = tree.url(".cache").path
        let initial = try totals(fixture.store, tree.root.path)
        await fixture.exclude([folder])
        await fixture.checkpoint()
        let omitted = try totals(fixture.currentStore, tree.root.path)
        #expect(omitted.files == 1 && omitted.bytes == 4)
        #expect(try totals(fixture.currentStore, folder) == Totals(bytes: 0, files: 0, allocated: nil))
        let saved = try IndexPersistence.load(from: fixture.config.file, storage: fixture.config.storage).0
        #expect(try totals(saved, tree.root.path) == omitted)
        await fixture.exclude([])
        await fixture.checkpoint()
        #expect(try totals(fixture.currentStore, tree.root.path) == initial)
        #expect(fixture.currentStore.read { $0.lookup(folder + "/one") == nil })
    }

    @Test func failedOrPartialListingsNeverReplaceACompleteSummary() async throws {
        let tree = try TestTree(".state/", ".cache/data", ".cache/more")
        let folder = tree.url(".cache").path
        let fixture = try await IndexWorkerFixture.start(tree, read: { path, items, names, buffer, stop in
            let status = BulkDirectoryReader.readIndexedDirectory(path, items: &items, names: &names, buffer: buffer, shouldStop: stop)
            if path == folder { items.removeLast(min(1, items.count)); return EACCES }
            return status
        })
        let initial = try totals(fixture.store, folder)
        await afterQuiet(fixture, file: folder + "/data", sequence: 10)
        #expect(try totals(fixture.store, folder) == initial)
        let id = try #require(fixture.store.read { $0.lookup(folder) })
        var pass = IndexRefreshPass()
        let reconciler = IndexReconciler(reads: fixture.worker.scopedFiles().reads, shouldStopRefresh: { false })
        _ = reconciler.repair(IndexRepair.Batch(folders: [(id, folder)], end: Int(id) + 1), in: fixture.store,
                              config: fixture.config, pass: &pass)
        let after = try totals(fixture.store, folder)
        #expect(after.files == initial.files && after.bytes == initial.bytes && after.allocated == nil)
        #expect(fixture.store.read { $0.flags[Int(id)] & IndexStore.Flag.unreadDirectory != 0 })
    }

    @Test func aCancelledConversionLeavesTheFullIndexAvailableForTheNextLaunch() async throws {
        let tree = try TestTree(".state/", "p/node_modules/dep/lib.js", "p/main.js")
        let fixture = try await IndexWorkerFixture.start(tree, fileDetail: .allFiles)
        let file = fixture.config.file
        let saved = try Data(contentsOf: file)
        let totalsBefore = try totals(fixture.store, tree.root.path)
        let unpublished = try IndexPersistence.load(from: file, storage: fixture.config.storage).0
        let packing = unpublished.read { IndexCompaction($0, summarizing: true, checkCancellation: {}) }
        try #require(packing.changesIDs)
        #expect(throws: CancellationError.self) {
            try unpublished.read { columns in
                _ = try packing.packed(columns) { throw CancellationError() }
            }
        }
        #expect(try Data(contentsOf: file) == saved)
        let reopened = try await IndexWorkerFixture.start(tree, storage: fixture.config.storage)
        #expect(try totals(reopened.store, tree.root.path) == totalsBefore)
        #expect(reopened.store.read { $0.lookup(tree.url("p/main.js").path) != nil })
        #expect(reopened.store.read { $0.lookup(tree.url("p/node_modules/dep/lib.js").path) == nil })
    }

    @Test(arguments: [-1, 0, Int.max])
    func malformedItemNamesCannotPublishPartialDirectTotals(_ length: Int) {
        let item = ScannedItem(nameOffset: 1, nameLength: length, isDirectory: false, isPackage: false, isSymlink: false,
                               isHidden: false, isMountPoint: false, size: 12, mtime: 20)
        let names = Array("abc".utf8)
        for summarizing in [true, false] {
            #expect(IndexFolderListing(items: [item], names: names, path: "/root", summarizing: summarizing) == nil)
        }
    }

    @Test func migratingDuringARepairResumesAtTheNextSurvivingDirectory() async throws {
        let tree = try TestTree(".state/", "p/node_modules/a", "p/node_modules/b", "p/node_modules/pkg/sub/old", "p/kept")
        let fixture = try await IndexWorkerFixture.start(tree, fileDetail: .allFiles)
        let count = fixture.store.read { $0.count }
        let sub = tree.url("p/node_modules/pkg/sub").path
        let cursor = try #require(fixture.store.read { $0.lookup(sub) })
        let repair = IndexRepair(journal: ["journal"], nextEntry: Int(cursor))
        try IndexPersistence.save(fixture.store, eventID: fixture.eventID, journal: ["journal"],
                                  excluded: Array(fixture.config.excluded), to: fixture.config.file,
                                  storage: fixture.config.storage, repair: repair)
        try tree.add(["p/node_modules/pkg/sub/new"])
        let scans = OSAllocatedUnfairLock(initialState: 0)
        let reads = OSAllocatedUnfairLock(initialState: [String]())
        let resumed = try await IndexWorkerFixture.start(tree, storage: fixture.config.storage, read: { path, items, names, buffer, stop in
            reads.withLock { $0.append(path) }
            return BulkDirectoryReader.readIndexedDirectory(path, items: &items, names: &names, buffer: buffer, shouldStop: stop)
        }, scan: { _, _, _, _, _ in
            scans.withLock { $0 += 1 }
            return EIO
        })
        try await resumed.waitForRepair()
        #expect(scans.withLock { $0 } == 0)
        let saved = try IndexPersistence.load(from: resumed.config.file, storage: resumed.config.storage).0
        #expect(reads.withLock { $0 } == [sub])
        #expect(try totals(saved, tree.url("p/node_modules").path).files == 4)
        #expect(saved.read { $0.count == count - 3 && $0.lookup(tree.url("p/kept").path) != nil })
    }

    @Test func replacingAFileWithAFolderAndRemovingThatFolderUpdatesEveryAncestor() async throws {
        let tree = try TestTree(".state/", ".cache/entry", ".cache/neighbor/file")
        let fixture = try await IndexWorkerFixture.start(tree)
        let path = tree.url(".cache/entry")
        let parent = tree.url(".cache").path
        let neighbor = try totals(fixture.store, tree.url(".cache/neighbor").path)
        try FileManager.default.removeItem(at: path)
        try tree.add([".cache/entry/a", ".cache/entry/b"])
        await afterQuiet(fixture, file: path.path, sequence: 10)
        let folder = try totals(fixture.store, path.path)
        #expect(folder.files == 2 && folder.bytes == 2 * ".cache/entry/a".utf8.count)
        #expect(try totals(fixture.store, parent).bytes == folder.bytes + neighbor.bytes)
        #expect(try totals(fixture.store, tree.root.path).files == 3)
        try FileManager.default.removeItem(at: path)
        await afterQuiet(fixture, file: path.path, sequence: 20)
        #expect(fixture.store.read { $0.lookup(path.path) } == nil)
        #expect(try totals(fixture.store, parent) == neighbor)
        #expect(try totals(fixture.store, tree.root.path).files == 1)
    }
}
