import Foundation
import os

/// One group of sibling reads. Each worker stops at its byte budget. Folders it did not
/// start remain on the reconciler's work list, distinct from failed or cancelled reads.
nonisolated struct IndexFolderPrefetch: Sendable {
    typealias Folder = IndexRefreshPass.Folder

    struct Result: Sendable {
        let error: Int32
        let listing: IndexFolderListing?

        static func prepare(_ read: IndexFolderReads.Listing, at path: String, summarizing: Bool) -> Self {
            guard read.status == 0 else { return Self(error: read.status, listing: nil) }
            let listing = IndexFolderListing(items: read.items, names: read.names, path: path, summarizing: summarizing)
            return Self(error: listing == nil ? EIO : 0, listing: listing)
        }
    }

    struct State {
        private var pending: ArraySlice<Folder>
        private var completed: [Int32: Result] = [:]
        // An interrupted listing stops new work. Only the owner can cancel other active reads.
        private enum Phase { case reading, interrupted, cancelled }
        private var phase = Phase.reading

        init(_ folders: [Folder]) { pending = folders[...] }

        var shouldStopActiveRead: Bool { phase == .cancelled }

        mutating func cancel() { phase = .cancelled }

        mutating func take() -> Folder? {
            phase == .reading ? pending.popFirst() : nil
        }

        mutating func finish(_ folder: Folder, with result: Result) {
            completed[folder.id] = result
            if result.error == ECANCELED, phase == .reading { phase = .interrupted }
        }

        mutating func result() -> (byID: [Int32: Result], cancelled: Bool) {
            if phase != .reading {
                for folder in pending { completed[folder.id] = Result(error: ECANCELED, listing: nil) }
            }
            return (completed, phase != .reading)
        }
    }

    private let state: OSAllocatedUnfairLock<State>
    private let group = DispatchGroup()

    init(_ folders: [Folder], in store: IndexStore, reads: IndexFolderReads, workers: Int,
         shouldStop: @escaping @Sendable () -> Bool) {
        let summarized = store.read { storage in
            Set(folders.compactMap { storage.summarizesFiles(in: $0.id) ? $0.id : nil })
        }
        let state = OSAllocatedUnfairLock(initialState: State(folders))
        self.state = state
        let stopped: @Sendable () -> Bool = { shouldStop() || state.withLock { $0.shouldStopActiveRead } }
        BulkDirectoryReader.startParallel(workers: workers, qos: .utility, group: group) { _ in
            var budget = reads.batchBytes
            while budget > 0, !shouldStop(), let folder = state.withLock({ $0.take() }) {
                let read = reads.readFolder(folder.path, shouldStop: stopped)
                budget -= read.storageBytes
                let result = Result.prepare(read, at: folder.path, summarizing: summarized.contains(folder.id))
                state.withLock { $0.finish(folder, with: result) }
            }
        }
    }

    func wait() -> (byID: [Int32: Result], cancelled: Bool) {
        group.wait()
        return state.withLock { $0.result() }
    }

    func cancelAndWait() {
        state.withLock { $0.cancel() }
        group.wait()
    }
}
