import CoreServices
import CryptoKit
import Foundation
import Testing
import os
@testable import StrataIndex
@testable import StrataModel
@testable import StrataSearch

struct IndexScopedSearchTests {
    private static let files = [
        ".state/", "p/Cargo.toml", "p/main.rs", "p/target/release/lib.so", "p/target/debug/lib.so",
        "p/target/debug/.hidden.so", "p/target/debug/sub/Café.TXT", "p/target/log.txt",
        "js/node_modules/pkg/data.js", "js/node_modules/pkg/.ignore", ".cache/compiler/unit.o",
        "ordinary/target/report.txt"
    ]

    @Test func ordinarySearchSkipsNoiseWhileExplicitScopesCanReadItsFiles() async throws {
        let folders = ["Tool.app", "Tool.app/Contents", ".git/objects", ".Trash", ".svn", ".hg",
                       "Library/Mobile Documents", "Library/repo/target"]
        let tree = try TestTree([".state/", "Library/repo/Cargo.toml", "project/report.txt", ".hidden/report.txt"]
                                + folders.map { $0 + "/report.txt" })
        let noise: Set<String> = [tree.url("Library").path]
        let full = try await IndexWorkerFixture.start(tree, fileDetail: .allFiles, noise: noise)
        let reads = OSAllocatedUnfairLock(initialState: [String]())
        let compact = try await IndexWorkerFixture.start(tree, storage: full.config.storage, noise: noise,
                                                        read: { path, items, names, buffer, stop in
            reads.withLock { $0.append(path) }
            return BulkDirectoryReader.readIndexedDirectory(path, items: &items, names: &names, buffer: buffer, shouldStop: stop)
        })
        func matches(_ text: String) -> [String] {
            let query = IndexQuery.parse(text)
            let expected = IndexSearch.run(query, in: full.store, limit: 50)
            let actual = IndexSearch.run(query, in: compact.store, limit: 50, scopedFiles: compact.worker.scopedFiles())
            #expect(actual.hits.map(\.path).sorted() == expected.hits.map(\.path).sorted(), "\(text)")
            return actual.hits.map(\.path)
        }
        #expect(matches("report").count == 1)
        #expect(matches("in:.hidden report").count == 1)
        #expect(matches("kind:app Tool").contains(tree.url("Tool.app").path))
        #expect(reads.withLock { $0.isEmpty })
        for folder in folders {
            let path = tree.url(folder).path
            #expect(compact.store.read { $0.lookup(path + "/report.txt") == nil })
            #expect(matches("in:\"\(path)\" report").contains(path + "/report.txt"), "\(folder)")
        }
        for scope in [".git", ".Trash", ".hg", ".svn", "Tool.app", "Library", "target"] {
            #expect(!matches("in:\(scope) report").isEmpty, "\(scope)")
        }
    }

    @Test func explicitScopesUseTheSameFiltersRankingAndMetadataAsTheFullIndex() async throws {
        let tree = try TestTree(Self.files)
        let full = try await IndexWorkerFixture.start(tree, fileDetail: .allFiles)
        let compact = try await IndexWorkerFixture.start(tree, storage: full.config.storage)
        let generated = tree.url("p/target").path
        let debug = tree.url("p/target/debug").path
        let queries = ["in:target ext:so", "in:target lib -release", "in:target kind:folder",
                       "in:target ext:txt size:>1b", "in:target café", "in:target case: Café",
                       "target/debug/sub/cafe", "in:target regex:^lib[.]so$", "in:target .hidden",
                       "in:node_modules ext:js", "node_modules/pkg/data", "in:.cache unit.o",
                       "in:\(generated) lib", "in:\(debug) ext:so", "in:\(debug) kind:file",
                       "in:target kind:file", "in:target ext:txt log", "in:target missing"]
        #expect(compact.store.read { $0.count } < full.store.read { $0.count })
        for text in queries {
            let query = IndexQuery.parse(text)
            let reference = IndexSearch.run(query, in: full.store, limit: 50)
            let result = IndexSearch.run(query, in: compact.store, limit: 50, scopedFiles: compact.worker.scopedFiles())
            #expect(result.total == reference.total, "\(text)")
            let sorted = result.hits.sorted { $0.path < $1.path }
            let expected = reference.hits.sorted { $0.path < $1.path }
            #expect(sorted.map(\.path) == expected.map(\.path), "\(text)")
            #expect(sorted.map(\.score) == expected.map(\.score), "\(text)")
            #expect(sorted.map(\.size) == expected.map(\.size), "\(text)")
            #expect(sorted.map(\.allocatedSize) == expected.map(\.allocatedSize), "\(text)")
            #expect(sorted.map(\.mtime) == expected.map(\.mtime), "\(text)")
        }
        let query = IndexQuery.parse("in:target kind:file")
        let counted = IndexSearch.run(query, in: compact.store, limit: 0, scopedFiles: compact.worker.scopedFiles())
        #expect(counted.hits.isEmpty && counted.total == 5)
        let first = IndexSearch.run(query, in: compact.store, limit: 1, scopedFiles: compact.worker.scopedFiles())
        #expect(first.hits.count == 1 && first.total == counted.total)
    }

    @Test func ordinarySearchAndExcludedOrUnrelatedFoldersNeverReadGeneratedFiles() async throws {
        let tree = try TestTree(Self.files)
        let excluded = tree.url("p/target/release").path
        let unread = tree.url("p/target/debug/sub").path
        let reads = OSAllocatedUnfairLock(initialState: [String]())
        let fixture = try await IndexWorkerFixture.start(tree, excluding: [excluded], read: { path, items, names, buffer, stop in
            reads.withLock { $0.append(path) }
            return BulkDirectoryReader.readIndexedDirectory(path, items: &items, names: &names, buffer: buffer, shouldStop: stop)
        }, scan: { path, items, names, buffer, stop in
            if path == unread { return EACCES }
            return BulkDirectoryReader.readIndexedDirectory(path, items: &items, names: &names, buffer: buffer, shouldStop: stop)
        })
        let before = fixture.store.read { $0.count }
        func search(_ text: String) -> [String] {
            IndexSearch.run(IndexQuery.parse(text), in: fixture.store, limit: 25,
                            scopedFiles: fixture.worker.scopedFiles()).hits.map(\.path)
        }
        for text in ["lib", ".so", "in:target kind:folder", "node_modules", "in:target re:[", "in:\(excluded) lib"] {
            #expect(!search(text).contains { $0.hasSuffix("/lib.so") })
        }
        #expect(reads.withLock { $0.isEmpty })
        #expect(search("in:target lib") == [tree.url("p/target/debug/lib.so").path])
        #expect(Set(reads.withLock { $0 }) == Set(["p/target", "p/target/debug"].map { tree.url($0).path }))
        #expect(fixture.store.read { $0.count == before && $0.lookup(tree.url("p/target/debug/lib.so").path) == nil })
    }

    @Test func aSmallProjectKeepsGlobalRankingWithoutWalkingTheRestOfTheIndex() async throws {
        let project = "work/selected"
        let files = ["main.swift", "lib/main.swift", "lib/Main.txt", "lib/.hidden.txt", "a/Café.txt", ".cache/main.swift"]
        let tree = try TestTree([".state/", "work/other/main.swift"] + files.map { project + "/" + $0 }
                                + (0..<192).map { "unrelated/source-\($0).swift" })
        let fixture = try await IndexWorkerFixture.start(tree)
        let scope = tree.url(project).path
        let query = IndexQuery.parse("in:\(scope) main")
        let plan = try #require(fixture.store.read { IndexSearch.Plan(query, in: $0) })
        #expect(plan.traversalRoot == fixture.store.read { $0.lookup(scope) })
        for text in ["main", "case: Main", "lib/main", "ext:swift", "kind:folder", "size:>0b", "cafe", ".txt", "re:^m"] {
            var local = IndexQuery.parse(text)
            local.scopePath = scope
            let reference = IndexSearch.run(.parse("in:selected \(text)"), in: fixture.store, limit: 3)
            let result = IndexSearch.run(local, in: fixture.store, limit: 3, scopedFiles: fixture.worker.scopedFiles())
            #expect(reference.total > 0 && result.total == reference.total, "\(text)")
            #expect(result.hits.map(\.path) == reference.hits.map(\.path), "\(text)")
            #expect(result.hits.map(\.score) == reference.hits.map(\.score), "\(text)")
        }
        let outputs = IndexQuery.parse("in:\(scope) in:.cache main")
        let matches = IndexSearch.run(outputs, in: fixture.store, limit: 3, scopedFiles: fixture.worker.scopedFiles())
        #expect(matches.hits.map(\.path) == [scope + "/.cache/main.swift"])
    }

    @Test func aScopedSearchSpansBatchesWithoutReadingSiblingsOrLosingMatchingFolders() async throws {
        let folders = (0..<40).map { ".cache/pkg/part-\($0)" }
        let tree = try TestTree([".state/", ".cache/other/data.txt", ".cache/pkg-old/data.txt"]
                                + folders.map { $0 + "/data.txt" })
        let reads = OSAllocatedUnfairLock(initialState: [String]())
        let fixture = try await IndexWorkerFixture.start(tree)
        defer { withExtendedLifetime(fixture) {} }
        let owner = fixture.worker.scopedFiles()
        let reader = IndexFolderReads(readFolder: { path, items, names, buffer, stop in
            reads.withLock { $0.append(path) }
            return BulkDirectoryReader.readIndexedDirectory(path, items: &items, names: &names, buffer: buffer, shouldStop: stop)
        }, batchBytes: 1)
        let files = IndexScopedFiles(reads: reader, exclusions: owner.exclusions, isInvalidated: owner.isInvalidated)
        let scope = tree.url(".cache/pkg").path
        func search(_ text: String) -> (hits: [IndexHit], total: Int) {
            var query = IndexQuery.parse(text)
            query.scopePath = scope
            return IndexSearch.run(query, in: fixture.store, limit: 3, scopedFiles: files)
        }
        let directories = search("kind:folder part")
        #expect(directories.hits.count == 3 && directories.total == folders.count)
        #expect(reads.withLock { $0.isEmpty })
        let matches = search("ext:txt")
        #expect(matches.total == folders.count && matches.hits.count == 3)
        #expect(matches.hits.allSatisfy { $0.path.hasPrefix(scope + "/part-") })
        #expect(reads.withLock { $0.sorted() } == ([scope] + folders.map { tree.url($0).path }).sorted())
        reads.withLock { $0.removeAll() }
        let qualified = search("pkg/part-27/data")
        #expect(qualified.total == 1 && qualified.hits.map(\.path) == [scope + "/part-27/data.txt"])
        #expect(reads.withLock { $0 } == [scope + "/part-27"])
    }

    @Test func aNewMountOrPendingExclusionCannotBeReadThroughAnEarlierStore() async throws {
        let tree = try TestTree(".state/", "p/target/a.txt", "p/Cargo.toml")
        let folder = tree.url("p/target").path
        let mounted = OSAllocatedUnfairLock(initialState: Set<String>())
        let reads = OSAllocatedUnfairLock(initialState: [String]())
        let fixture = try await IndexWorkerFixture.start(tree, read: { path, items, names, buffer, stop in
            reads.withLock { $0.append(path) }
            return BulkDirectoryReader.readIndexedDirectory(path, items: &items, names: &names, buffer: buffer, shouldStop: stop)
        }, mounted: { _ in mounted.withLock { $0 } })
        func search(_ files: IndexScopedFiles) -> [String] {
            IndexSearch.run(.parse("in:target ext:txt"), in: fixture.store, limit: 5, scopedFiles: files).hits.map(\.path)
        }
        let access = fixture.worker.scopedFiles()
        mounted.withLock { $0 = [folder] }
        #expect(search(access).isEmpty)
        mounted.withLock { $0 = [] }
        #expect(search(fixture.worker.scopedFiles(excluding: [folder])).isEmpty)
        fixture.worker.invalidateGeneratedSearches()
        #expect(search(access).isEmpty)
        #expect(reads.withLock { $0.isEmpty })
        #expect(search(fixture.worker.scopedFiles()) == [folder + "/a.txt"])
        #expect(reads.withLock { $0 } == [folder])
    }

    @Test func aNewExclusionIsRespectedBeforeTheLoadedStoreHasBeenReconciled() async throws {
        let tree = try TestTree(".state/", ".cache/item.txt")
        let fixture = try await IndexWorkerFixture.start(tree)
        var config = fixture.config
        let excluded = tree.url(".cache").path
        config.excluded.insert(excluded)

        let read = OSAllocatedUnfairLock(initialState: [String]())
        let checked = OSAllocatedUnfairLock(initialState: false)
        let worker = IndexWorker(watchesChanges: false, readDirectory: { path, items, names, buffer, stop in
            read.withLock { $0.append(path) }
            return BulkDirectoryReader.readIndexedDirectory(path, items: &items, names: &names, buffer: buffer, shouldStop: stop)
        })
        worker.onStore = { [weak worker] store in
            guard let worker, let id = store.read({ $0.lookup(excluded) }),
                  store.read({ $0.sizes[Int(id)].files }) == 1 else { return }
            // The folder still has its saved total. Policy changes take effect before it is emptied.
            let matches = IndexSearch.run(.parse("in:.cache ext:txt"), in: store, limit: 1,
                                          scopedFiles: worker.scopedFiles())
            checked.withLock { $0 = matches.total == 0 }
        }
        await withCheckedContinuation { done in worker.start(config) { done.resume() } }
        #expect(checked.withLock { $0 })
        #expect(read.withLock { $0.isEmpty })
    }

    @Test func cachedFolderSearchResultsExpireWithTheirWorkerConfiguration() async throws {
        let tree = try TestTree(".state/", ".cache/item.txt")
        let fixture = try await IndexWorkerFixture.start(tree)
        let source = IndexSearch.Source(store: fixture.store, scopePath: tree.root.path, depth: 1,
                                        cache: IndexSearch.ResultCache(), scopedFiles: fixture.worker.scopedFiles())
        let query = "in:.cache ext:txt"
        let first = await IndexSearch.understand(query, sources: [source], limit: 5)
        #expect(first.hits.map(\.path) == [tree.url(".cache/item.txt").path])
        fixture.worker.invalidateGeneratedSearches()
        let stale = await IndexSearch.understand(query, sources: [source], limit: 5)
        #expect(stale.hits.isEmpty && stale.total == 0)
    }

    @Test func searchAccessDoesNotKeepItsWorkerAlive() {
        var worker: IndexWorker? = IndexWorker(watchesChanges: false)
        let released = { [weak worker] in worker == nil }
        let access = worker?.scopedFiles()
        #expect(access?.isInvalidated() == false)
        worker = nil
        #expect(released())
        #expect(access?.isInvalidated() == true)
    }

    @Test func realBrowserSearchAndSizesUseTheWorkersReaderIncludingShortScopePaths() async throws {
        let tree = try TestTree("home/code/node_modules/dependency/a.js", "home/code/main.js", "Apps/", "state/")
        let reads = OSAllocatedUnfairLock(initialState: [String]())
        let worker = IndexWorker(watchesChanges: false, readDirectory: { path, items, names, buffer, stop in
            reads.withLock { $0.append(path) }
            return BulkDirectoryReader.readIndexedDirectory(path, items: &items, names: &names, buffer: buffer, shouldStop: stop)
        })
        let index = FileIndex.over(tree, following: try Prefs.isolated(), key: SymmetricKey(size: .bits256), makeWorker: { worker })
        let group = tree.url("home/code/node_modules")
        let folder = group.appending(path: "dependency")
        let file = folder.appending(path: "a.js")
        index.start()
        await index.settled()
        await withCheckedContinuation { done in worker.saveWhenIdle { done.resume() } }
        try #require(index.isReady)
        #expect(index.folderSize(folder)?.files == 1)
        #expect(index.childFolderSizes(group).values.first?.bytes == index.folderSize(folder)?.bytes)
        #expect(await index.search("ext:js")?.hits.map(\.path) == [tree.url("home/code/main.js").path])
        #expect(reads.withLock { $0.isEmpty })
        #expect(await index.search("ext:js", in: folder)?.hits.map(\.path) == [file.path])
        #expect(await index.understand("ext:js", in: folder)?.hits.map(\.path) == [file.path])
        #expect(reads.withLock { $0 } == [folder.path, folder.path])
        index.turn(on: false)
        await index.settled()
    }

    @Test(arguments: [false, true])
    func anEqualSizeRenameRefreshesOnlyInterestedSearches(coalesced: Bool) async throws {
        let tree = try TestTree(".state/", ".cache/first")
        let fixture = try await IndexWorkerFixture.start(tree)
        let changes = OSAllocatedUnfairLock(initialState: [IndexChanges]())
        fixture.worker.onChange = { change in changes.withLock { $0.append(change) } }
        let old = tree.url(".cache/first"), new = tree.url(".cache/other")
        try FileManager.default.moveItem(at: old, to: new)
        let flags = FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsFile | kFSEventStreamEventFlagItemRenamed)
        let event: FSEventsStream.Event = coalesced
            ? .change(new.deletingLastPathComponent().path, id: fixture.eventID + 10)
            : .init(path: new.path, flags: flags, id: fixture.eventID + 10)
        fixture.worker.receive([event])
        await fixture.checkpoint()
        fixture.clock.withLock { $0 += 31_000_000_000 }
        await fixture.checkpoint()
        let change = try #require(changes.withLock { $0.last })
        #expect(change.affects(new.path) && !change.affectsSearch && !change.affectsCapacity)
        let result = IndexSearch.run(.parse("in:.cache other"), in: fixture.store, limit: 10,
                                     scopedFiles: fixture.worker.scopedFiles())
        #expect(result.hits.map(\.path) == [new.path])
        #expect(fixture.store.read { $0.deletedCount() } == 0)
    }

    @Test func replacingAnIndexedFolderWithALinkCannotExposeItsTarget() async throws {
        let tree = try TestTree(".state/", ".cache/pkg/old", "outside/private.txt")
        let fixture = try await IndexWorkerFixture.start(tree)
        try FileManager.default.removeItem(at: tree.url(".cache/pkg"))
        try tree.add([".cache/pkg -> outside"])
        let result = IndexSearch.run(.parse("in:.cache private"), in: fixture.store, limit: 10,
                                     scopedFiles: fixture.worker.scopedFiles())
        #expect(result.total == 0 && result.hits.isEmpty)
        #expect(tree.text("outside/private.txt") == "outside/private.txt")
    }

    enum Stop: Sendable { case cancel, changeExclusions, retire }

    @Test(arguments: [Stop.cancel, .changeExclusions, .retire])
    func cancellingAHeldSearchDropsAllResultsAndLeavesTheStoreWritable(_ reason: Stop) async throws {
        let tree = try TestTree(".state/", ".cache/a.txt", ".cache/more/b.txt")
        let reached = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        let fixture = try await IndexWorkerFixture.start(tree, read: { path, items, names, buffer, stop in
            reached.signal()
            _ = release.wait(timeout: .now() + 15)
            return BulkDirectoryReader.readIndexedDirectory(path, items: &items, names: &names, buffer: buffer, shouldStop: stop)
        })
        defer { release.signal() }
        let store = fixture.store
        let access = fixture.worker.scopedFiles()
        defer { withExtendedLifetime(fixture.worker) {} }
        let search = Task.detached {
            IndexSearch.run(.parse("in:.cache ext:txt"), in: store, limit: 1, scopedFiles: access,
                            isCancelled: { cancelled.withLock { $0 } })
        }
        try #require(try await TestWork.run { reached.wait(timeout: .now() + 15) == .success })
        let writable = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            store.write { _ in _ = writable.signal() }
        }
        try #require(try await TestWork.run { writable.wait(timeout: .now() + 15) == .success })
        switch reason {
        case .cancel:
            cancelled.withLock { $0 = true }
        case .changeExclusions:
            fixture.worker.invalidateGeneratedSearches()
        case .retire:
            await withCheckedContinuation { done in fixture.worker.retire(removing: fixture.config.file) { done.resume() } }
        }
        let result = await search.value
        #expect(access.isInvalidated() == (reason != .cancel))
        #expect(result.total == 0 && result.hits.isEmpty)
    }
}
