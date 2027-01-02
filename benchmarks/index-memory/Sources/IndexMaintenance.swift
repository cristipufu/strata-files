import CoreServices
import IndexBenchMetrics
import StrataIndex
import Synchronization

/// Drive the same maintenance requests on both stores. All timer boundaries use the tree's clock.
nonisolated struct IndexMaintenance {
    let worker: IndexWorker
    let tree: GeneratedTree

    func run() async throws {
        switch tree.workload.phase {
        case .churn: try await churn()
        case .refresh: await refresh()
        case .repair: try await repair()
        case .build, .reopen, .verify: break
        }
    }

    private func churn() async throws {
        let changes = Mutex(IndexChanges())
        worker.onChange = { batch in changes.withLock { $0.formUnion(batch) } }
        let paths = tree.workload.changedPaths
        // The fixture changes one directory in each independent generated tree. Only
        // the oldest excess trees may be read before the quiet interval elapses.
        let excess = max(0, paths.count - IndexWaitingTrees.treeLimit)
        var eventID = FSEventsStream.currentEventID
        for revision in 1...tree.workload.rounds {
            tree.replaceOutputs(revision)
            let before = tree.listings
            sendEvents(paths, revision: revision, eventID: &eventID)
            await flush()
            let early = tree.listings - before
            guard early == excess else { throw BenchError("Expected \(excess) early listings, observed \(early)") }
            tree.settle()
            await flush()
            guard tree.listings - before == paths.count else { throw BenchError("Expected one read per affected directory") }
        }
        let updates = changes.withLock { $0 }
        guard updates.hasChanges, updates.affectsCapacity, !updates.affectsSearch, !updates.affectsRecents else {
            throw BenchError("Generated changes must update totals without refreshing ordinary search or Recents")
        }
    }

    private func sendEvents(_ paths: [String], revision: Int, eventID: inout UInt64) {
        switch tree.workload.events {
        case .folders:
            for _ in 0..<4 {
                worker.receive(paths.map { path in
                    eventID += 1
                    return FSEventsStream.Event(path: path, flags: 0, id: eventID)
                })
            }
        case .files:
            for path in paths { replaceFiles(in: path, revision: revision, eventID: &eventID) }
        }
    }

    /// Keep the simulated event stream bounded independently of the size of the tree.
    private func replaceFiles(in path: String, revision: Int, eventID: inout UInt64) {
        let batchSize = 256
        var batch = [FSEventsStream.Event]()
        let removed = FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsFile | kFSEventStreamEventFlagItemRemoved)
        let created = FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsFile | kFSEventStreamEventFlagItemCreated)
        for i in 0..<tree.workload.files {
            eventID += 1
            batch.append(.init(path: path + "/artifact-\(revision - 1)-\(i).bin", flags: removed, id: eventID))
            eventID += 1
            batch.append(.init(path: path + "/artifact-\(revision)-\(i).bin", flags: created, id: eventID))
            if batch.count == batchSize {
                worker.receive(batch)
                batch.removeAll(keepingCapacity: true)
            }
        }
        if !batch.isEmpty { worker.receive(batch) }
    }

    /// A recursive filesystem event prefetches siblings in parallel. The project directories
    /// are visited first, then the generated trees that the worker set aside for quiet.
    private func refresh() async {
        let flags = FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs)
        worker.receive([.init(path: tree.workload.root, flags: flags, id: FSEventsStream.currentEventID)])
        await flush()
        tree.settle()
        await flush()
    }

    /// A gap in history makes the worker compare all folders to disk. The last batch commits
    /// its checkpoint before announcing readiness. Keep the stream independent of the worker.
    private func repair() async throws {
        let (phases, output) = AsyncStream<IndexWorker.Phase>.makeStream(bufferingPolicy: .bufferingNewest(1))
        defer { output.finish() }
        worker.onPhase = { output.yield($0) }
        let flags = FSEventStreamEventFlags(kFSEventStreamEventFlagRootChanged)
        worker.receive([.init(path: tree.workload.root, flags: flags, id: 0)])
        for await phase in phases {
            if phase == .ready {
                await flush()
                return
            }
            if phase == .unavailable { throw BenchError("Repair failed") }
        }
        throw CancellationError()
    }

    private func flush() async {
        await withCheckedContinuation { done in worker.saveWhenIdle { done.resume() } }
    }
}
