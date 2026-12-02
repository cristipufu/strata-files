import Foundation

/// A gap requires comparing directories with disk. Parent IDs precede children, including newly
/// appended ones. The next ID is therefore a compact, resumable cursor over the existing index.
nonisolated package struct IndexRepair: Codable, Equatable, Sendable {
    let journal: [String]
    var nextEntry = 0

    private static let entriesPerBatch = 4096
    private static let foldersPerBatch = 64

    struct Batch {
        private static let maximumPause: TimeInterval = 0.05
        var folders: [IndexRefreshPass.Folder] = []
        var end: Int

        /// Give other work a turn between directory reads. A slow disk already provides
        /// backpressure, so a long read adds at most 50 ms, and cursor-only batches run immediately.
        func pause(afterNanoseconds elapsed: UInt64) -> TimeInterval {
            guard !folders.isEmpty else { return 0 }
            return min(Double(elapsed) / 1_000_000_000, Self.maximumPause)
        }
    }

    func batch(in store: IndexStore, config: IndexConfig) -> Batch {
        store.read { storage in
            var batch = Batch(end: nextEntry)
            let limit = min(storage.count, nextEntry + Self.entriesPerBatch)
            while batch.end < limit, batch.folders.count < Self.foldersPerBatch {
                let index = batch.end
                let id = Int32(index)
                if storage.isLive(id), storage.isDirectory(id) {
                    // Verify a parent before prefetching its children. Its read may discover a
                    // deletion, a replacement, a mount, or that its contents are inaccessible.
                    if Int(storage.parent[index]) >= nextEntry { break }
                    if let folder = storage.repairFolder(id, config: config) {
                        batch.folders.append(folder)
                    }
                }
                batch.end += 1
            }
            return batch
        }
    }
}

extension IndexStore.Storage {
    nonisolated fileprivate func repairFolder(_ id: Int32, config: IndexConfig) -> IndexRefreshPass.Folder? {
        guard flags[Int(id)] & IndexStore.Flag.mountPoint == 0 else { return nil }
        var ancestor = parent[Int(id)]
        while ancestor >= 0 {
            if flags[Int(ancestor)] & (IndexStore.Flag.unreadDirectory | IndexStore.Flag.mountPoint) != 0 { return nil }
            ancestor = parent[Int(ancestor)]
        }
        let path = path(of: id)
        return config.leavesOut(path) ? nil : (id, path)
    }
}
