import Foundation
import Testing
import os
@testable import Strata
@testable import StrataIndex
@testable import StrataSearch
@testable import StrataSupport

struct IndexFolderSearchOwnershipTests {
    @Test func aCachedScanAndItsQueryReleaseThePreviousStoreWhenTheOwnerReplacesIt() throws {
        var current: IndexStore? = IndexStore()
        let wasReleased = { [weak previous = current] in previous == nil }
        let parts = FolderSearch.IndexedParts(store: try #require(current), roots: [.init(path: "/fixture/home", depth: 1)])
        let scan = FolderSearch(path: "/fixture", indexed: parts, queue: FolderSearch.scanQueue)
        let query = FolderSearch.Query("in:target item", in: scan)
        #expect(scan.usesIndex && scan.canServe("/fixture"))

        current = nil
        withExtendedLifetime(query) {
            #expect(wasReleased())
            #expect(!scan.usesIndex && !scan.canServe("/fixture"))
        }
    }

    @Test @MainActor func searchingAboveAWorkerRootReusesItsNamesAndTotalsWithEitherPathSpelling() async throws {
        let tree = try TestTree("projects/repo/source.txt", "projects/repo/.build/output", "projects/other.txt")
        try Data(repeating: 1, count: 2048).write(to: tree.url("projects/repo/.build/output"))
        let root = tree.url("projects/repo")
        let store = IndexStore(fileDetail: .searchableFiles)
        let id = store.write { $0.addRoot(path: root.path, mtime: 0) }
        IndexScanner(store: store, excluded: [], noiseFolders: []).scan([(id, root.path)], threads: 1)
        store.write { $0.aggregate() }
        let environment = try IndependentEnvironment()
        defer { withExtendedLifetime(environment) {} }
        let index = FileIndex(storage: environment.storage, copies: environment.services.copies,
                              preferences: environment.preferences, store: store)
        try tree.add(["projects/repo/unindexed.txt"])
        let queue = DispatchQueue(label: "Search above an indexed folder")
        for parent in [tree.root, tree.root.lexicallyStandardized] {
            let parts = try #require(await index.indexedParts(inside: parent))
            #expect(parts.roots.map(\.depth) == [2])
            #expect(parts.roots.map(\.path) == [root.lexicallyStandardized.path])
            let scan = FolderSearch(path: await FolderSearch.path(of: parent), indexed: parts, queue: queue)
            scan.start()
            await withCheckedContinuation { done in queue.async { done.resume() } }
            let names = await FolderSearch.Query("ext:txt", in: scan).results()
            #expect(names.hits.map { URL(filePath: $0.path).lastPathComponent }.sorted() == ["other.txt", "source.txt"])
            for spelling in [PathSpelling.system(root.path), PathSpelling.short(root.path)] {
                let scoped = await FolderSearch.Query("in:\(spelling) ext:txt", in: scan).results()
                #expect(scoped.hits.map { URL(filePath: $0.path).lastPathComponent } == ["source.txt"])
            }
            let ancestor = tree.url("projects").path
            for spelling in [PathSpelling.system(ancestor), PathSpelling.short(ancestor)] {
                let both = await FolderSearch.Query("in:\(spelling) ext:txt", in: scan).results()
                #expect(both.hits.map { URL(filePath: $0.path).lastPathComponent }.sorted() == ["other.txt", "source.txt"])
            }
            let progress = scan.scannedCount
            let build = try #require(store.read { $0.lookup(tree.url("projects/repo/.build").path) })
            let query = "kind:folder size:>1kb projects"
            let projects = tree.url("projects").lexicallyStandardized.path
            for bytes: Int64 in [2_048, 0, 4_096, 4_096, 512, 2_048] {
                store.write { columns in
                    let difference = bytes - columns.sizes[Int(build)].bytes
                    columns.propagateTotals(from: build, bytes: difference, files: 0, allocatedBytes: 0)
                }
                let folders = await FolderSearch.Query(query, in: scan).results()
                #expect(folders.hits.map(\.path) == (bytes > 1_024 ? [projects] : []))
            }
            #expect(scan.scannedCount == progress)
        }
    }

    @Test func pollingSharesOneListingAndTheNextRequestSeesAnEqualSizeRename() async throws {
        let tree = try TestTree(".state/", "home/.cache/old.txt")
        let reads = OSAllocatedUnfairLock(initialState: [String]())
        let fixture = try await IndexWorkerFixture.start(tree, read: { path, items, names, buffer, stop in
            reads.withLock { $0.append(path) }
            return BulkDirectoryReader.readIndexedDirectory(path, items: &items, names: &names, buffer: buffer, shouldStop: stop)
        })
        defer { withExtendedLifetime(fixture) {} }
        let parts = FolderSearch.IndexedParts(store: fixture.store, roots: [.init(path: tree.url("home").path, depth: 1)],
                                               scopedFiles: fixture.worker.scopedFiles())
        let scan = FolderSearch(path: tree.root.path, indexed: parts, queue: FolderSearch.scanQueue)
        let text = "in:.cache ext:txt"
        let request = FolderSearch.Query(text, in: scan)
        let old = tree.url("home/.cache/old.txt"), new = tree.url("home/.cache/new.txt")
        for _ in 0..<3 {
            #expect(await request.results().hits.map(\.path) == [old.path])
        }
        let folder = tree.url("home/.cache").path
        #expect(reads.withLock { $0 } == [folder])

        try FileManager.default.moveItem(at: old, to: new)
        let refreshed = FolderSearch.Query(text, in: scan)
        #expect(await refreshed.results().hits.map(\.path) == [new.path])
        #expect(reads.withLock { $0 } == [folder, folder])

        await fixture.exclude([folder])
        #expect(!scan.canServe(tree.root.path))
        #expect(await refreshed.results().hits.isEmpty)
        #expect(reads.withLock { $0 } == [folder, folder])
    }
}
