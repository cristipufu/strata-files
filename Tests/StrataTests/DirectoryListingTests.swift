import Foundation
import Synchronization
import Testing
@testable import Strata
@testable import StrataConnections
@testable import StrataFiles

/// Every listing of a local folder is read a batch at a time on threads of its own, and a read nobody takes any more
/// stops between items: a folder that keeps changing doesn't pile up reads that each list it whole and sort it.
struct DirectoryListingTests {
    /// Counts the items an enumeration describes. At `pausingAt` it says so and waits until let go; at `cancellingAt`
    /// it cancels the enumeration itself, as a read cancelled just then would.
    private nonisolated final class Visits: Sendable {
        private let count = Mutex(0)
        private let enumeration = Mutex<DirectoryEnumeration?>(nil)
        private let pausingAt: Int?, cancellingAt: Int?
        private let paused = AsyncStream<Void>.makeStream()
        private let resume = DispatchSemaphore(value: 0)

        init(pausingAt: Int? = nil, cancellingAt: Int? = nil) { self.pausingAt = pausingAt; self.cancellingAt = cancellingAt }

        var visited: Int { count.withLock { $0 } }
        var enumerationIsCancelled: Bool { enumeration.withLock { $0?.isCancelled } == true }

        func enumerate(_ folder: URL) -> DirectoryEnumeration {
            let made = DirectoryEnumeration(folder, showHidden: false, applications: .standard) { [weak self] in self?.describe($0) }
            enumeration.withLock { $0 = made }
            return made
        }

        private func describe(_ url: URL) -> FileEntry? {
            let visit = count.withLock { count in count += 1; return count }
            if visit == cancellingAt { enumeration.withLock { $0 }?.cancel() }
            if visit == pausingAt {
                paused.continuation.yield()
                resume.wait()
            }
            return FileEntry(url: url)
        }

        func waitUntilPaused() async {
            var iterator = paused.stream.makeAsyncIterator()
            _ = await iterator.next()
        }

        func letGo() { resume.signal() }
    }

    private static let files = (0..<600).map { "file-\($0)" }

    @Test func aRepeatedListingRowIsAcceptedOnceOnlyWhileItStillNamesTheSameFile() throws {
        let tree = try TestTree("a", "ab", "a.txt")
        let chosen = try #require(FileEntry(url: tree.url("a")))
        func repeated(_ entry: FileEntry) throws -> [FileEntry] {
            let read = DirectoryEnumeration(tree.root, showHidden: true, applications: .standard) { url in
                switch url.lastPathComponent {
                case "a": chosen
                case "ab": entry
                default: FileEntry(url: url)
                }
            }
            return try read.next().entries
        }
        let rows = try repeated(chosen)
        #expect(rows.map(\.name).sorted() == ["a", "a.txt"])
        #expect(throws: CocoaError.self) { try repeated(chosen.with(kind: "Changed")) }
        try FileManager.default.moveItem(at: tree.url("a"), to: tree.url("saved"))
        try tree.add(["a"])
        #expect(throws: CocoaError.self) { try repeated(chosen) }
    }

    @Test(arguments: [false, true])
    func repeatedRowsAcrossBatchesMustStillMatchTheirFirstListing(changed: Bool) throws {
        let tree = try TestTree(Self.files)
        let seen = Mutex<(count: Int, first: FileEntry?)>((0, nil))
        let read = DirectoryEnumeration(tree.root, showHidden: true, applications: .standard) { url in
            seen.withLock { state in
                state.count += 1
                if state.count == 1 { state.first = FileEntry(url: url) }
                if state.count == 257 || state.count == 550 {
                    return changed ? state.first?.with(kind: "Changed") : state.first
                }
                return FileEntry(url: url)
            }
        }
        let first = try read.next()
        try #require(first.entries.count == 256 && !first.complete)
        if changed {
            #expect(throws: CocoaError.self) { try read.next() }
        } else {
            let second = try read.next()
            let entries = first.entries + second.entries
            #expect(second.complete && entries.count == Self.files.count - 2)
            #expect(Set(entries.map(\.fileViewKey)).count == entries.count)
        }
        #expect(tree.snapshot() == Self.files.sorted())
    }

    @Test func aCancelledEnumerationStopsBeforeItsNextItem() async throws {
        let tree = try TestTree(Self.files)
        let root = tree.root, whole = Visits()
        let listed = await OwnThread.run { Result { try whole.enumerate(root).next() } }
        #expect(try listed.get().entries.count == 256 && whole.visited == 256)

        let visits = Visits(cancellingAt: 10)
        let cancelled = await OwnThread.run { Result { try visits.enumerate(root).next() } }
        #expect(throws: CancellationError.self) { try cancelled.get() }
        #expect(visits.visited == 10)
        #expect(tree.snapshot() == Self.files.sorted())
    }

    @Test func cancellingAReadCancelsItsEnumerationWhileAnItemIsRead() async throws {
        let tree = try TestTree(Self.files)
        let root = tree.root, visits = Visits(pausingAt: 10)
        let read = Task { try await DirectoryLoader.read({ visits.enumerate(root) }) { _ in } }
        await visits.waitUntilPaused()
        read.cancel()
        #expect(visits.enumerationIsCancelled)
        visits.letGo()
        await #expect(throws: CancellationError.self) { try await read.value }
        #expect(visits.visited == 10)
        #expect(tree.snapshot() == Self.files.sorted())
    }

    @Test func aCancelledReadsEntriesAreNeverSorted() async throws {
        let tree = try TestTree("b.txt", "a.txt")
        let entries = try ["b.txt", "a.txt"].map { try #require(FileEntry(url: tree.url($0))) }
        let snapshot = BrowserOrdering.Snapshot(choice: .init(key: .name, ascending: true), foldersFirst: true)
        #expect(try await BrowserOrdering.sorted(entries, by: snapshot).map(\.name) == ["a.txt", "b.txt"])
        let sorting = Task { @MainActor in try await BrowserOrdering.sorted(entries, by: snapshot) }
        sorting.cancel()
        await #expect(throws: CancellationError.self) { try await sorting.value }
        #expect(tree.snapshot() == ["a.txt", "b.txt"])
    }

    private actor Refreshes {
        private(set) var folders: [URL] = []
        func add(_ folder: URL) { folders.append(folder) }
    }

    private nonisolated struct ContainerProvider: CopyProvider {
        let root: URL
        let refreshes: Refreshes
        func contains(_ url: URL) -> Bool {
            let path = url.standardizedFileURL.fileViewKey, root = root.standardizedFileURL.fileViewKey
            return root.contains(path)
        }
        func isPlaceholder(_ url: URL) -> Bool { false }
        func refresh(_ folder: URL) async { await refreshes.add(folder) }
        func invalidate(_ folder: URL) async {}
        func reveal(_ url: URL) async -> Bool { false }
        func fetch(_ urls: [URL]) async throws {}
        func fetchSelection(_ urls: [URL], limit: Int64) async {}
        func prepareForCopying(_ urls: [URL]) async throws {}
        func message(for error: Error, about url: URL) -> String { error.localizedDescription }
        func displayPath(_ url: URL) -> String? { nil }
        func sourceName(_ url: URL) -> String? { nil }
    }

    @Test func containerFoldersListThroughTheirProviderAsContainersAndStacks() async throws {
        let tree = try TestTree("local/notes/")
        let store = ContainerCopyStore(root: tree.url("containers"))
        let engine = ContainerEngine(socket: "/tmp/strata-test.sock", name: "Docker", apiVersion: "1.41")
        func container(_ name: String, _ id: Character, project: String? = nil) -> ContainerInfo {
            ContainerInfo(id: String(repeating: id, count: 64), name: name, image: "nginx", state: .running, status: "Up",
                          created: nil, mounts: [], ports: [],
                          compose: project.map { ComposeLabels(project: $0, service: name, workingDirectory: nil) })
        }
        let web = try store.prepare(container("web", "a"), on: engine)
        let db = try store.prepare(container("db", "b", project: "shop"), on: engine)
        let engineFolder = web.deletingLastPathComponent(), stack = db.deletingLastPathComponent()
        let refreshes = Refreshes()
        let copies = CopyProviders([ContainerProvider(root: store.root, refreshes: refreshes)],
                                   remoteCopies: RemoteCopyStore(root: tree.url("servers"), server: { _ in nil }),
                                   containerCopies: store, clipboardRoot: tree.url("clipboard"))
        let before = tree.snapshot()
        let container = String(localized: "Container", comment: "Kind of item: a Docker container's files")
        let compose = String(localized: "Stack", comment: "Kind of item: a Compose project's containers")
        func kinds(_ listing: Listing) -> [String: String] {
            Dictionary(uniqueKeysWithValues: listing.entries.map { ($0.name, $0.kind) })
        }

        let engineListing = try await DirectoryLoader.load(engineFolder, showHidden: false, copies: copies)
        #expect(kinds(engineListing) == ["web": container, "shop": compose])
        #expect(kinds(try await DirectoryLoader.load(stack, showHidden: false, copies: copies)) == ["db": container])
        let streamed = Mutex<[DirectoryLoader.Batch]>([])
        try await DirectoryLoader.stream(engineFolder, showHidden: false, applications: .standard, copies: copies) { batch in
            streamed.withLock { $0.append(batch) }
        }
        let batches = streamed.withLock { $0 }
        #expect(batches.count == 1 && batches.first?.complete == true)
        #expect(batches.first.map { kinds(Listing(folder: $0.folder, entries: $0.entries)) } == ["web": container, "shop": compose])
        // A folder of this Mac isn't the provider's, and its folders are only folders.
        let local = try await DirectoryLoader.load(tree.url("local"), showHidden: false, copies: copies)
        #expect(local.entries.map(\.name) == ["notes"] && !local.entries.contains { [container, compose].contains($0.kind) })
        #expect(await refreshes.folders == [engineFolder, stack, engineFolder])
        #expect(tree.snapshot() == before)
    }
}
