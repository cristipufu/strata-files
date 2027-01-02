import Foundation

/// Searches a folder the index doesn't cover (outside your home folder and Applications, another disk, a folder left
/// out of the index) by reading it into a temporary store with the index's own scanner and running the index's own
/// search over that, so the same queries match and rank the same way. Matches can be read while the scan runs.
///
/// One scan serves every search typed in the same folder for a while, so refining a query doesn't read the folder again.
package nonisolated final class FolderSearch: @unchecked Sendable {
    /// Indexed folders inside the searched one (your home folder inside `/Users`): not read again, taken from the index.
    package struct IndexedParts: Sendable {
        package struct Root: Sendable {
            package let path: String
            /// Levels below the searched folder.
            package let depth: Int
        }

        /// A finished scan stays reusable for a minute. Only the index owner keeps its current
        /// store alive between queries, so a replacement can release the previous columns at once.
        private weak var source: IndexStore?
        package let roots: [Root]
        let scopedFiles: IndexScopedFiles?

        package init(store: IndexStore, roots: [Root], scopedFiles: IndexScopedFiles? = nil) {
            source = store
            self.roots = roots
            self.scopedFiles = scopedFiles
        }

        var currentStore: IndexStore? {
            scopedFiles?.isInvalidated() == true ? nil : source
        }

        func totals() -> [(String, Int64, UInt32)] {
            guard let store = currentStore else { return [] }
            return store.read { storage in
                roots.compactMap { root in
                    storage.lookupScope(root.path).map { (root.path, storage.sizes[Int($0)].bytes, storage.sizes[Int($0)].files) }
                }
            }
        }
    }

    package let folder: String
    private let indexed: IndexedParts?
    private let store = IndexStore()
    private let scanner: IndexScanner
    private let queue: DispatchQueue
    private let lock = NSLock()
    private let totalsUpdate = NSLock()
    private var finished = false
    private var finishedAt: Date?

    /// Where a scan reads unless told otherwise: it blocks while it reads, so it runs on a queue rather than in the task
    /// pool.
    package static let scanQueue = DispatchQueue.global(qos: .userInitiated)

    /// `path`: where the folder searched really is (`FolderSearch.path(of:)`).
    /// Where `folder` really is, its links followed: asked of its disk, away from the main thread.
    @concurrent package static func path(of folder: URL) async -> String {
        folder.resolvingSymlinksInPath().lexicallyStandardized.path
    }

    /// `leftOut`: folders inside the one searched that are not to be read (`FileIndex.foldersLeftOut`).
    package init(path: String, indexed: IndexedParts?, leavingOut leftOut: Set<String> = [], queue: DispatchQueue) {
        folder = path
        self.indexed = indexed
        self.queue = queue
        // The index's own folders are skipped, and those it is told to leave out (they still show up as entries).
        // Build and cache folders count as noise, like in the index.
        scanner = IndexScanner(store: store, excluded: leftOut.union(indexed?.roots.map(\.path) ?? []), noiseFolders: [])
    }

    /// Items read so far.
    package var scannedCount: Int { scanner.scannedCount }

    /// Whether part of the answer comes from the index (an indexed folder inside this one).
    package var usesIndex: Bool { indexed?.currentStore != nil }

    package var isFinished: Bool {
        lock.withLock { finished }
    }

    /// Whether another search in `folder` can use this scan instead of reading the folder again: while it's still
    /// reading, and for a minute after it's done (counted from the end, so a slow network share stays reusable too).
    /// Whether this scan can answer a search of the folder at `path` (`FolderSearch.path(of:)`).
    package func canServe(_ path: String) -> Bool {
        guard path == folder, !scanner.isCancelled else { return false }
        if let indexed, indexed.currentStore == nil { return false }
        return lock.withLock { finishedAt.map { Date().timeIntervalSince($0) < 60 } ?? true }
    }

    package func cancel() {
        scanner.cancel()
    }

    /// Starts reading the folder on all cores (the scanner doesn't cross into other disks), then totals folder sizes so
    /// size filters work on folders too.
    package func start() {
        queue.async { [self] in
            let root = store.write { store in store.addRoot(path: folder, mtime: 0) }
            scanner.scan([(id: root, path: folder)], threads: IndexScanner.threadCount(for: folder))
            if !scanner.isCancelled { store.write { $0.aggregate() } }
            lock.withLock {
                finished = true
                finishedAt = Date()
            }
        }
    }

    /// The listing is reusable, but an indexed root skipped by the scan can change
    /// between queries. Serialize the read and its delta without nesting store locks.
    private func refreshTotals(from parts: IndexedParts) {
        guard isFinished else { return }
        totalsUpdate.withLock {
            guard !Task.isCancelled, !scanner.isCancelled else { return }
            let totals = parts.totals()
            guard !Task.isCancelled, !scanner.isCancelled else { return }
            store.write { storage in
                for (path, bytes, files) in totals {
                    guard let id = storage.lookupScope(path) else { continue }
                    let previous = storage.sizes[Int(id)]
                    storage.propagateTotals(from: id, bytes: bytes - previous.bytes,
                                            files: Int64(files) - Int64(previous.files), allocatedBytes: 0)
                }
            }
        }
    }

    /// A growing scan can be polled repeatedly. Reuse its indexed matches only for this
    /// request so a refresh of the same text can find a rename with unchanged folder totals.
    package struct Query: Sendable {
        private let scan: FolderSearch
        private let text: String
        private let indexResults = IndexSearch.ResultCache()

        package init(_ text: String, in scan: FolderSearch) {
            self.text = text
            self.scan = scan
        }

        @concurrent package func results(limit: Int = 500) async -> (hits: [IndexHit], total: Int, interpretation: SearchFilter?) {
            var sources = [IndexSearch.Source(store: scan.store, scopePath: nil, depth: 0)]
            if let parts = scan.indexed, let store = parts.currentStore {
                scan.refreshTotals(from: parts)
                sources += parts.roots.map {
                    IndexSearch.Source(store: store, scopePath: $0.path, depth: $0.depth, cache: indexResults,
                                       scopedFiles: parts.scopedFiles)
                }
            }
            return await IndexSearch.understand(text, sources: sources, limit: limit)
        }
    }
}
