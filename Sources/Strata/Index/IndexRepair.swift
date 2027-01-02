import Foundation

/// Progress comparing the index with disk after a gap in filesystem events. Parents precede
/// their children. Compaction remaps these positions before the next batch begins.
nonisolated package struct IndexRepair: Codable, Equatable, Sendable {
    let journal: [String]

    // Older builds read only nextEntry. Leave it at zero until the sweep has covered the prefix.
    private enum CodingKeys: String, CodingKey { case journal, linearCursor = "nextEntry", sweep }
    private var linearCursor: Int
    private var sweep: Sweep?
    var nextEntry: Int { sweep?.cursor ?? linearCursor }

    /// Finish the previously unvisited entries first, then revisit the prefix before following
    /// any newly appended IDs. Freeze the end so a growing index still wraps under repeated loss.
    private struct Sweep: Codable, Equatable {
        let start: Int
        let end: Int
        var cursor: Int
        var afterPrefix: Int

        var visitingSuffix: Bool { cursor >= start }
        var limit: Int { visitingSuffix ? end : start }
    }

    init(journal: [String], nextEntry: Int = 0) {
        self.journal = journal
        linearCursor = nextEntry
    }

    func coveringNewGap(entryCount: Int) -> IndexRepair {
        let end = sweep.flatMap { $0.visitingSuffix ? $0.end : nil } ?? entryCount
        guard nextEntry > 0, nextEntry < end else { return IndexRepair(journal: journal) }
        var renewed = IndexRepair(journal: journal)
        renewed.sweep = Sweep(start: nextEntry, end: end, cursor: nextEntry, afterPrefix: end)
        return renewed
    }

    /// Renumber the next row and both ends of a wrapped repair together. Positions between
    /// removed rows move to the next surviving row. An empty phase is already complete.
    func remapped(_ position: (Int) -> Int) -> IndexRepair {
        let next = position(nextEntry)
        guard let sweep else { return IndexRepair(journal: journal, nextEntry: next) }
        let start = position(sweep.start)
        let end = position(sweep.end)
        let afterPrefix = position(sweep.afterPrefix)
        if !sweep.visitingSuffix, next == start {
            return IndexRepair(journal: journal, nextEntry: afterPrefix)
        }
        if start == 0 { return IndexRepair(journal: journal, nextEntry: min(next, afterPrefix)) }
        if start == end { return IndexRepair(journal: journal, nextEntry: sweep.visitingSuffix ? 0 : next) }

        // If every deferred row was removed we owe the prefix only, then the new tail.
        let deferredGone = sweep.visitingSuffix && afterPrefix == next
        var mapped = IndexRepair(journal: journal)
        mapped.sweep = Sweep(start: start, end: end, cursor: next == end ? 0 : next,
                             afterPrefix: deferredGone ? end : afterPrefix)
        return mapped
    }

    func isValid(entryCount: Int) -> Bool {
        guard (0...entryCount).contains(nextEntry) else { return false }
        guard let sweep else { return true }
        return linearCursor == 0 && sweep.start > 0 && sweep.start < sweep.end && sweep.end <= entryCount
            && nextEntry < sweep.end && (sweep.start...sweep.end).contains(sweep.afterPrefix)
            && (!sweep.visitingSuffix || sweep.afterPrefix == sweep.end || sweep.afterPrefix < nextEntry)
    }

    /// The batch may stop between listings on quit or when it reaches the read budget.
    mutating func advance(to next: Int, in batch: Batch) {
        guard var sweep else { linearCursor = next; return }
        let visitingSuffix = sweep.visitingSuffix
        if let deferred = batch.firstDeferred, deferred < next {
            sweep.afterPrefix = min(sweep.afterPrefix, deferred)
        }
        if !visitingSuffix, next == sweep.start {
            linearCursor = sweep.afterPrefix
            self.sweep = nil
            return
        }
        sweep.cursor = visitingSuffix && next == sweep.end ? 0 : next
        self.sweep = sweep
    }

    func isFinished(entryCount: Int) -> Bool { sweep == nil && linearCursor == entryCount }

    private static let entriesPerBatch = 4096
    private static let foldersPerBatch = 64

    struct Batch {
        private static let maximumPause: TimeInterval = 0.05
        var folders: [IndexRefreshPass.Folder] = []
        var end: Int
        /// Earliest skipped child whose unread ancestor is still due in the prefix.
        var firstDeferred: Int?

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
            let suffixStart = sweep.flatMap { $0.visitingSuffix ? $0.start : nil }
            let phaseEnd = sweep?.limit ?? storage.count
            let limit = min(phaseEnd, nextEntry + Self.entriesPerBatch)
            while batch.end < limit, batch.folders.count < Self.foldersPerBatch {
                let index = batch.end
                let id = Int32(index)
                if storage.isLive(id), storage.isDirectory(id) {
                    // Verify a parent before prefetching its children. Its read may discover a
                    // deletion, a replacement, a mount, or that its contents are inaccessible.
                    if Int(storage.parent[index]) >= nextEntry { break }
                    storage.collectRepairFolder(id, config: config, suffixStart: suffixStart, into: &batch)
                }
                batch.end += 1
            }
            return batch
        }
    }
}

extension IndexStore.Storage {
    nonisolated fileprivate func collectRepairFolder(_ id: Int32, config: IndexConfig, suffixStart: Int?,
                                                     into batch: inout IndexRepair.Batch) {
        guard flags[Int(id)] & IndexStore.Flag.mountPoint == 0 else { return }
        var ancestor = parent[Int(id)]
        while ancestor >= 0 {
            let flags = self.flags[Int(ancestor)]
            if flags & IndexStore.Flag.mountPoint != 0 { return }
            if flags & IndexStore.Flag.unreadDirectory != 0 {
                // A parent before the cursor might become readable when the prefix is checked.
                if let suffixStart, Int(ancestor) < suffixStart, batch.firstDeferred == nil {
                    batch.firstDeferred = Int(id)
                }
                return
            }
            ancestor = parent[Int(ancestor)]
        }
        let path = path(of: id)
        if !config.leavesOut(path) { batch.folders.append((id, path)) }
    }
}
