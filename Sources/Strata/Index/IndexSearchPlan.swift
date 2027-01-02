import Foundation

nonisolated extension IndexSearch {
    static let entriesPerWorker = 50_000
    static let parallelism = 4

    /// One scope, clock and set of filters for indexed entries and any explicitly requested files from summarized folders.
    struct Plan: Sendable {
        let query: IndexQuery
        let count: Int
        let scopeID: Int32?
        let extensions: [UInt64]
        let excludedFlags: UInt16
        let singleTerm: [UInt8]?
        let now = Int(Date().timeIntervalSince1970)
        let searchesScopedFiles: Bool
        let traversalRoot: Int32?
        let chains: [[[UInt8]]]

        init?(_ query: IndexQuery, in store: borrowing IndexStore.Storage) {
            guard store.count > 0, !query.invalidRegex else { return nil }
            count = store.count
            let scope = query.scopePath.flatMap { store.lookupScope($0) }
            guard query.scopePath == nil || scope != nil else { return nil }
            scopeID = scope
            var scoped = query
            let insideNoise = scope.map { store.isNoise($0) || store.isOpaquePackage($0) } ?? false
            traversalRoot = scope.flatMap { Self.shouldFollowChildren(of: $0, in: store) ? $0 : nil }
            if insideNoise { scoped.includeNoise = true }
            if let scope, store.flags[Int(scope)] & IndexStore.Flag.hidden != 0 { scoped.includeHidden = true }
            self.query = scoped
            excludedFlags = IndexStore.Flag.deleted
                | (scoped.includeNoise ? 0 : IndexStore.Flag.noise)
                | (scoped.includeHidden ? 0 : IndexStore.Flag.hidden)
            singleTerm = !scoped.hasFilters && scoped.terms.count == 1 ? scoped.terms.first : nil
            chains = query.pathTerms.compactMap { $0.count > 1 ? Array($0.dropLast()) : nil } + query.scopeNames.map { [$0] }
            searchesScopedFiles = store.fileDetail == .searchableFiles && scoped.includeNoise
                && scoped.kind != .folder && scoped.kind != .app
                && (insideNoise || !scoped.scopeNames.isEmpty || !scoped.pathTerms.isEmpty)
            guard let packed = IndexSearch.requestedExtensions(query) else { return nil }
            extensions = packed
        }

        /// Use the folder count as an estimate only. A narrow query avoids scanning the
        /// whole index, while a broad query benefits from parallel, contiguous reads.
        private static func shouldFollowChildren(of id: Int32, in store: borrowing IndexStore.Storage) -> Bool {
            guard store.isDirectory(id) else { return false }
            if store.summarizesFiles(in: id) { return true }
            let limit = min(entriesPerWorker, store.count / (2 * parallelism))
            return store.sizes[Int(id)].files < limit
        }

        /// A narrow folder search uses the same ordered ancestor matches as the full-index
        /// progress columns, without allocating a row per unrelated item.
        func matchesAncestors(from parent: Int32, in columns: IndexStore.Columns) -> Bool {
            for chain in chains {
                var ancestor = parent
                for part in chain.reversed() {
                    while ancestor >= 0, !IndexSearch.matchesFolderPart(part, at: Int(ancestor), in: columns) {
                        ancestor = columns.parent[Int(ancestor)]
                    }
                    guard ancestor >= 0 else { return false }
                    ancestor = columns.parent[Int(ancestor)]
                }
            }
            return true
        }
    }

    /// A subtree walk visits only the chosen folder's descendants. Whole-index
    /// searches enumerate row numbers in their original order.
    struct Rows {
        private let root: Int32?
        private let excludedFlags: UInt16
        private let end: Int32
        private var next: Int32
        var hasMore: Bool { next >= 0 }

        init(_ plan: Plan) {
            root = plan.traversalRoot
            excludedFlags = plan.excludedFlags
            end = Int32(plan.count)
            next = root ?? 0
        }

        /// The store only appends rows or marks them deleted. A compaction publishes a
        /// different store. Skip new rows if a refresh prepended them between batches.
        mutating func take(in storage: borrowing IndexStore.Storage) -> Int32? {
            guard hasMore else { return nil }
            let id = next
            if let root {
                next = following(id, through: root, in: storage)
            } else {
                next = id + 1 < end ? id + 1 : -1
            }
            return id
        }

        private func following(_ id: Int32, through root: Int32, in storage: borrowing IndexStore.Storage) -> Int32 {
            let index = Int(id)
            if id < end, storage.flags[index] & excludedFlags == 0, storage.firstChild[index] >= 0 {
                return storage.firstChild[index]
            }
            var current = id
            while current >= 0, current != root {
                let sibling = storage.nextSibling[Int(current)]
                if sibling >= 0 { return sibling }
                current = storage.parent[Int(current)]
            }
            return -1
        }
    }
}
