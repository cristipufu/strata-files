import Foundation
import StrataSupport

/// Access to the owning worker's folder readers for one configuration. A cancelled search or
/// a retired owner can stop an in-flight read without cancelling other consumers of the index.
nonisolated package struct IndexScopedFiles: Sendable {
    let reads: IndexFolderReads
    let exclusions: @Sendable ([String]) -> IndexExcludedFolders
    package let isInvalidated: @Sendable () -> Bool
}

/// A search explicitly scoped into a summarized folder. Directory rows supply the traversal,
/// including exclusions. Only immediate files are read, and no listing is added to the index.
nonisolated struct IndexScopedSearch {
    let plan: IndexSearch.Plan
    let store: IndexStore
    let files: IndexScopedFiles
    let isCancelled: @Sendable () -> Bool

    private func shouldStop() -> Bool { isCancelled() || files.isInvalidated() }

    private typealias Flag = IndexStore.Flag
    private typealias Matches = RankedCandidates<Int32, IndexHit>
    private static let foldersPerBatch = 16
    private static let rowsPerPass = 4096
    private static let blocked = Flag.deleted | Flag.unreadDirectory | Flag.mountPoint | Flag.symlink

    private struct Folder {
        let id: Int32
        let path: String
        let depth: Int
    }

    func run(limit: Int) -> (hits: [IndexHit], total: Int) {
        guard !shouldStop() else { return ([], 0) }
        let roots = store.read { $0.roots.map(\.path) }
        let excluded = files.exclusions(roots)
        var found = Matches(limit: limit)
        var rows = IndexSearch.Rows(plan)
        while rows.hasMore {
            guard !shouldStop() else { return ([], 0) }
            let folders = batch(from: &rows, excluding: excluded)
            collectFiles(in: folders, into: &found)
        }
        guard !shouldStop() else { return ([], 0) }
        let best = found.best()
        return (best.map(\.value), found.total)
    }

    /// No store lock or borrowed columns are held over I/O. A cancelled read can finish
    /// on its own thread without keeping the search, store or caller alive.
    private func collectFiles(in folders: [Folder], into found: inout Matches) {
        var pending = folders[...]
        while !pending.isEmpty, !shouldStop() {
            let listings = files.reads.readFolderBatch(pending.map(\.path), shouldStop: shouldStop)
            guard !listings.isEmpty else { return }
            for (folder, listing) in zip(pending, listings) where listing.status == 0 {
                guard !shouldStop() else { return }
                collect(listing, in: folder, into: &found)
            }
            pending = pending.dropFirst(listings.count)
        }
    }

    /// Avoid building a second, unbounded list of paths for a broad scope such as in:node_modules.
    private func batch(from rows: inout IndexSearch.Rows, excluding excluded: IndexExcludedFolders) -> [Folder] {
        store.read { storage in
            var result: [Folder] = []
            storage.withColumns { columns in
                for index in 0..<Self.rowsPerPass {
                    if index.isMultiple(of: 256), shouldStop() { break }
                    guard result.count < Self.foldersPerBatch, let id = rows.take(in: storage) else { break }
                    guard id < plan.count, storage.summarizesFiles(in: id),
                          let depth = IndexSearch.depth(from: id, columns, in: plan.scopeID),
                          eligible(id, in: columns) else { continue }
                    let path = storage.path(of: id)
                    if !excluded.covers(path) { result.append(Folder(id: id, path: path, depth: depth)) }
                }
            }
            return result
        }
    }

    private func eligible(_ id: Int32, in columns: IndexStore.Columns) -> Bool {
        guard plan.query.includeHidden || columns.flags[Int(id)] & Flag.hidden == 0 else { return false }
        var ancestor = id
        while ancestor >= 0 {
            if columns.flags[Int(ancestor)] & Self.blocked != 0 { return false }
            ancestor = columns.parent[Int(ancestor)]
        }
        return plan.matchesAncestors(from: id, in: columns)
    }

    private func collect(_ listing: IndexFolderReads.Listing, in folder: Folder, into found: inout Matches) {
        listing.names.withUnsafeBufferPointer { names in
            for start in stride(from: 0, to: listing.items.count, by: Self.rowsPerPass) {
                guard !shouldStop() else { return }
                let end = min(listing.items.count, start + Self.rowsPerPass)
                store.read { storage in
                    storage.withColumns { columns in
                        guard eligible(folder.id, in: columns) else { return }
                        for index in start..<end {
                            if index.isMultiple(of: 256), shouldStop() { return }
                            let item = listing.items[index]
                            guard !item.isDirectory, item.hasName(in: names.count) else { continue }
                            let name = UnsafeBufferPointer(rebasing: names[item.nameRange])
                            consider(item, named: name, in: folder, columns: columns, into: &found)
                        }
                    }
                }
            }
        }
    }

    private func consider(_ item: ScannedItem, named name: UnsafeBufferPointer<UInt8>, in folder: Folder,
                          columns: IndexStore.Columns, into found: inout Matches) {
        var flags = Flag.noise
        if item.isHidden { flags |= Flag.hidden }
        guard IndexSearch.passesFilters(flags, size: item.size, mtime: item.mtime, plan: plan) else { return }
        if name.contains(where: { $0 >= 0x80 }) { flags |= Flag.unicodeName }
        guard let base = IndexSearch.nameScore(Int(folder.id), flags, name, plan, columns) else { return }
        let score = IndexSearch.ranked(base, depth: folder.depth, nameLength: name.count, flags: flags,
                                       mtime: item.mtime, now: plan.now)
        found.add(id: Int32(clamping: found.total), score: Int32(clamping: score),
                  value: IndexHit(path: folder.path + "/" + String(decoding: name, as: UTF8.self),
                                  isDirectory: false, isPackage: false, size: item.size, files: 1,
                                  mtime: item.mtime, score: score, allocatedSize: item.allocatedSize))
    }
}
