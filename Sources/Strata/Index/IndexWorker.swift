import Foundation
import StrataSupport
import os
#if canImport(StrataModel)
import StrataModel
#endif

/// What to index. Changing exclusions only rescans the affected folders.
nonisolated package struct IndexConfig: Sendable {
    package var roots: [String]
    package var excluded: Set<String> { didSet { exclusions = IndexExcludedFolders(excluded) } }
    private var exclusions: IndexExcludedFolders
    package var noise: Set<String>
    package var file: URL
    /// Whose key seals `file`.
    package var storage: SecureStorage.Context

    package init(roots: [String], excluded: Set<String>, noise: Set<String>, file: URL, storage: SecureStorage.Context) {
        self.roots = roots
        self.excluded = excluded
        exclusions = IndexExcludedFolders(excluded)
        self.noise = noise
        self.file = file
        self.storage = storage
    }

    /// Whether the index leaves `path` out: an excluded folder, or anything inside one.
    package func leavesOut(_ path: String) -> Bool {
        exclusions.covers(path)
    }
}

/// Owns the index on a private serial queue: loads or builds it, applies FSEvents changes, saves it.
nonisolated package final class IndexWorker: @unchecked Sendable {
    package typealias DirectoryRead = @Sendable (String, inout [ScannedItem], inout [UInt8], UnsafeMutableRawBufferPointer, () -> Bool) -> Int32
    package typealias ItemRead = @Sendable (String, inout [ScannedItem], inout [UInt8]) -> Int32
    package typealias Schedule = @Sendable (TimeInterval, @escaping @Sendable () -> Void) -> Void

    private let log = Logger(subsystem: "dev.strata.app", category: "index")
    package enum Phase: Sendable, Equatable {
        case loading
        case scanning(items: Int)
        case ready
        case updating
        case unavailable
    }

    private let queue = DispatchQueue(label: "dev.strata.index", qos: .utility)
    private var config: IndexConfig? {
        // A root that does not answer is waited for: an index without it would replace one that has it.
        didSet {
            reads.alwaysWait(for: config?.roots ?? [])
            if oldValue?.roots != config?.roots || oldValue?.excluded != config?.excluded {
                searchPolicy.withLock { $0 = SearchPolicy(excluded: config?.excluded ?? []) }
            }
        }
    }
    private var store: IndexStore? {
        didSet { invalidateGeneratedSearches() }
    }
    private var lastEventID: UInt64 = 0
    private var pendingEventID: UInt64 = 0
    private var savedExcluded: Set<String> = []
    private var dirty = false
    private var pending = IndexRefreshTree()
    private var repair: IndexRepair?
    private var repairGeneration = UUID()
    private static let foldersPerFlush = 128
    private var nextBatchScheduled = false
    private var saveScheduled = false
    /// Folders left out since the last compaction: one compaction follows a run of quick edits.
    private var compactionScheduled = false
    private var hotFolders: IndexHotFolders
    private var waitingTrees = IndexWaitingTrees()
    private var treesTimer: (id: UUID, deadline: UInt64)?
    private var lossRecovery = IndexLossRecovery()
    /// Written once per loss, before waiting for a quiet interval. A crash during that
    /// wait must leave a durable request to verify the roots, even for a kernel drop.
    private var needsLossMarker = false
    private var recoveryTimer: (id: UUID, deadline: UInt64)?
    private var recoveryPoints = IndexRecoveryPoints()
    /// The journal the event IDs here belong to: nil when the volume of a watched folder has none.
    private var followedJournal: [String]?
    private let schedule: Schedule?
    // Search observes reconciled changes immediately. After a sudden exit the last durable cursor replays
    // events since this bounded checkpoint interval. Explicit saves, shutdown and loss markers bypass the timer.
    package static let defaultSaveInterval: TimeInterval = 60
    private static let minimumSaveRetryInterval: TimeInterval = 1
    package static let defaultFastFlushInterval: TimeInterval = 0.25
    package static let compactionDelay: TimeInterval = 1
    package static let defaultDeferredFlushInterval: TimeInterval = 2.0
    private let saveInterval: TimeInterval
    /// One transition accepts a rebuild or coalesces it with an existing request or scan.
    private enum ScanState {
        case idle, requested, scanning

        mutating func request() -> Bool {
            guard self == .idle else { return false }
            self = .requested
            return true
        }
    }

    private let scanState = OSAllocatedUnfairLock(initialState: ScanState.idle)
    private var rebuildPending: Bool { scanState.withLock { $0 == .requested } }

    /// Set at quit: catching up (a deep refresh can take minutes on a busy disk) gives up past it rather than hold quit.
    private let quitDeadline = OSAllocatedUnfairLock<UInt64?>(initialState: nil)
    /// Catching up stopped part way: the index isn't saved, so the file on disk keeps its older event ID and the next
    /// launch replays those changes.
    private var interrupted = false
    private let events = FSEventsStream()
    private let incoming: IndexEventInbox
    private let watchesChanges: Bool
    private let fileDetail: IndexFileDetail
    /// Every folder the index reads is read through this, so one that stops answering holds nothing up.
    private let reads: IndexFolderReads
    /// A search can start before a freshly loaded store has finished applying new exclusions.
    /// Capture the policy and its revision together without borrowing the worker's queue.
    private struct SearchPolicy: Sendable {
        var revision = UUID()
        let excluded: Set<String>
    }
    private let searchPolicy = OSAllocatedUnfairLock(initialState: SearchPolicy(excluded: []))
    private let startEvents: (@Sendable ([String], UInt64) -> Bool)?
    private let journal: @Sendable ([String]) -> [String]?
    private let mountedVolumes: IndexMountedVolumes.Reader
    /// The configuration as it was given, and the volumes last found mounted inside its roots, which only the
    /// worker looks up. `config`, the one followed, leaves those out as well.
    private var given: IndexConfig?
    private var mounted: Set<String> = []
    private let now: @Sendable () -> UInt64
    private var awaitingHistory = false
    private var watchingFailed = false
    private var eventGeneration = UUID()
    private var phase: Phase = .loading

    private func publish(_ phase: Phase) {
        guard self.phase != phase else { return }
        self.phase = phase
        onPhase?(phase)
    }

    /// Called with each new store (after loading or a full rebuild) and every phase change.
    package var onStore: (@Sendable (IndexStore) -> Void)?
    package var onPhase: (@Sendable (Phase) -> Void)?
    /// Called after changes were applied (sizes or entries).
    package var onChange: (@Sendable (IndexChanges) -> Void)?
    /// Called with the volumes mounted inside the roots when one is mounted or gone: the index leaves those out.
    package var onMountedVolumes: (@Sendable (Set<String>) -> Void)?

    /// Recorded batches can be applied without a live stream changing their order in headless tests.
    package init(watchesChanges: Bool = true, saveInterval: TimeInterval = IndexWorker.defaultSaveInterval,
                 fileDetail: IndexFileDetail = .searchableFiles,
                 fastFlushInterval: TimeInterval = IndexWorker.defaultFastFlushInterval,
                 deferredFlushInterval: TimeInterval = IndexWorker.defaultDeferredFlushInterval,
                 now: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
                 readClock: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
                 readDirectory: @escaping DirectoryRead = BulkDirectoryReader.readIndexedDirectory,
                 readItem: @escaping ItemRead = BulkDirectoryReader.readItem,
                 readScannedDirectory: @escaping DirectoryRead = BulkDirectoryReader.readIndexedDirectory,
                 startEvents: (@Sendable ([String], UInt64) -> Bool)? = nil,
                 journal: @escaping @Sendable ([String]) -> [String]? = FSEventsStream.journal(for:),
                 mountedVolumes: @escaping IndexMountedVolumes.Reader = IndexMountedVolumes.inside,
                 schedule: Schedule? = nil) {
        self.incoming = IndexEventInbox(now: now)
        self.watchesChanges = watchesChanges
        self.fileDetail = fileDetail
        self.saveInterval = saveInterval
        self.hotFolders = IndexHotFolders(fastInterval: fastFlushInterval, deferredInterval: deferredFlushInterval)
        self.now = now
        // Its patience runs by a clock of its own: the index's stands for hours in which nothing is read.
        reads = IndexFolderReads(readFolder: readDirectory, readScannedFolder: readScannedDirectory, readItem: readItem,
                                 now: readClock)
        self.startEvents = startEvents
        self.journal = journal
        self.mountedVolumes = mountedVolumes
        self.schedule = schedule
    }

    package func invalidateGeneratedSearches() {
        searchPolicy.withLock { $0.revision = UUID() }
    }

    /// The mount table can change between the worker's last refresh and a search. Consult it
    /// off the main thread once per explicit search, using this worker's own volume reader.
    package func scopedFiles(excluding chosen: Set<String> = []) -> IndexScopedFiles {
        let issued = searchPolicy.withLock { $0 }
        return IndexScopedFiles(reads: reads, exclusions: { [mountedVolumes] roots in
            IndexExcludedFolders(issued.excluded.union(mountedVolumes(roots)).union(chosen.map(PathSpelling.system)))
        }, isInvalidated: { [weak self] in
            guard let self else { return true }
            return self.searchPolicy.withLock { $0.revision != issued.revision } || self.shouldStopRefresh
        })
    }

    package func start(_ config: IndexConfig, importingPreviousIndex: Bool = true, completion: @escaping @Sendable () -> Void = {}) {
        queue.async {
            self.boot(config, importingPreviousIndex: importingPreviousIndex)
            completion()
        }
    }

    package func update(_ config: IndexConfig, completion: @escaping @Sendable () -> Void = {}) {
        queue.async(qos: .default, flags: .enforceQoS) {
            self.lookUpMountedVolumes(for: config)
            self.reconfigure(self.leavingOutMountedVolumes(config))
            completion()
        }
    }

    package func rebuildNow() {
        guard scanState.withLock({ $0.request() }) else { return }
        queue.async {
            guard self.rebuildPending else { return }
            self.rebuild()
        }
    }

    /// Writes the index now (used at quit). Sets the quit deadline so a running scan or refresh stops after 0.5 s;
    /// if a full scan is in progress, returns without waiting on `queue` since the index on disk (or the next launch's
    /// scan) covers it. Otherwise the write waits up to 5 s; if the queue is still busy (a disk slow to answer), the
    /// next launch catches up from the last save (saves are atomic, so one cut short by quitting leaves the previous file).
    package func saveNow() {
        quitDeadline.withLock { $0 = DispatchTime.now().uptimeNanoseconds + 500_000_000 }
        guard scanState.withLock({ $0 != .scanning }) else { return }
        let saved = DispatchSemaphore(value: 0)
        queue.async(qos: .userInitiated, flags: .enforceQoS) {
            self.save()
            saved.signal()
        }
        if saved.wait(timeout: .now() + 5) == .timedOut { log.info("Index still busy at quit; the next launch catches up") }
    }

    /// Writes any pending changes without a quit deadline (used before sleep).
    package func saveWhenIdle(includeDeferred: Bool = true, completion: @escaping @Sendable () -> Void = {}) {
        queue.async {
            self.compactIfNeeded()
            self.save(includeDeferred: includeDeferred)
            completion()
        }
    }

    /// Ends this worker for good, as turning the index off does. Work under way stops as it does at quit; then the
    /// event stream ends, the index and everything waiting on it are let go, and last the saved index at `file` is
    /// removed, so no save of this worker's brings it back. A retired worker is not started again: the next index has
    /// its own.
    package func retire(removing file: URL, completion: @escaping @Sendable () -> Void = {}) {
        quitDeadline.withLock { $0 = 0 }
        queue.async {
            self.events.stop()
            self.eventGeneration = UUID()
            self.discardQueuedWork()
            self.treesTimer = nil
            self.recoveryTimer = nil
            self.compactionScheduled = false
            self.repair = nil
            self.repairGeneration = UUID()
            self.store = nil
            self.config = nil
            IndexPersistence.remove(file)
            completion()
        }
    }

    /// Whether quit's deadline has passed or a full rebuild has been requested (any thread).
    private var shouldStopRefresh: Bool {
        pastQuitDeadline || rebuildPending
    }

    /// Whether quit's deadline has passed (any thread).
    private var pastQuitDeadline: Bool {
        quitDeadline.withLock { $0.map { DispatchTime.now().uptimeNanoseconds > $0 } ?? false }
    }

    /// Past the quit deadline or superseded by a requested rebuild: work in progress stops (and marks the batch
    /// as unfinished until the rebuild replaces it). On `queue`.
    private func stopForQuit(_ pass: inout IndexRefreshPass) -> Bool {
        guard shouldStopRefresh else { return false }
        pass.interrupted = true
        return true
    }

    private var reconciler: IndexReconciler {
        IndexReconciler(reads: reads) { [weak self] in
            self?.shouldStopRefresh == true
        }
    }

    // MARK: - Lifecycle (on `queue`)

    /// Looks up the volumes mounted inside the roots of `given`, the configuration from now on, and says which they
    /// are when that changed.
    private func lookUpMountedVolumes(for given: IndexConfig) {
        self.given = given
        let volumes = mountedVolumes(given.roots)
        guard volumes != mounted else { return }
        mounted = volumes
        onMountedVolumes?(volumes)
    }

    /// The configuration to follow for `given`: the volumes last found mounted are left out as well.
    private func leavingOutMountedVolumes(_ given: IndexConfig) -> IndexConfig {
        var config = given
        config.excluded.formUnion(mounted)
        return config
    }

    /// Looks at which volumes are mounted inside the roots before anything that changed is read. One mounted since
    /// is left out at once, so nothing on it is read; the folder of one that is gone is read again.
    private func noticeMountedVolumes() {
        guard let given, mountedVolumes(given.roots) != mounted else { return }
        lookUpMountedVolumes(for: given)
        reconfigure(leavingOutMountedVolumes(given))
    }

    private func boot(_ given: IndexConfig, importingPreviousIndex: Bool) {
        lookUpMountedVolumes(for: given)
        let config = leavingOutMountedVolumes(given)
        self.config = config
        repairGeneration = UUID()
        discardQueuedWork()
        publish(.loading)
        if let (loaded, header, restoredRoots) = savedIndex(config, importingPreviousIndex: importingPreviousIndex) {
            log.info("Loaded \(loaded.read { $0.count }) entries, replaying events since \(header.eventID)")
            let needsRepair = restoredRoots || (watchesChanges && !isKeptNow(header.journal, config))
            store = loaded
            onStore?(loaded)
            lastEventID = header.eventID
            pendingEventID = header.eventID
            followedJournal = header.journal
            savedExcluded = Set(header.excluded)
            recoveryPoints.restart(at: header.eventID)
            repair = restoredRoots ? nil : header.repair
            if needsRepair {
                beginRepair(config)
            } else {
                startWatching(config)
                if let repair {
                    log.info("Resuming index repair at entry \(repair.nextEntry)")
                    scheduleRepair(after: 0)
                }
            }
            // Also when the saved exclusions are the ones wanted: a folder among them may still hold entries.
            reconfigure(config, previous: savedExcluded)
            if loaded.read({ $0.databaseRevision == nil }) {
                dirty = true
                save()
            }
        } else {
            rebuild()
        }
    }

    /// The saved index, when it is one to go on from. One that is not is let go here, before everything is read
    /// again, so the two are never held together.
    private func savedIndex(_ config: IndexConfig, importingPreviousIndex: Bool) -> (IndexStore, IndexPersistence.Header, Bool)? {
        let loadResult = Result {
            try IndexPersistence.loadForStartup(from: config.file, storage: config.storage,
                                                importingPreviousIndex: importingPreviousIndex, fileDetail: fileDetail) {
                if self.pastQuitDeadline { throw CancellationError() }
            }
        }
        guard case .success(let (loaded, savedHeader)) = loadResult, savedHeader.roots.map(\.path) == config.roots else {
            log.info("Full scan: \(String(describing: loadResult.map { $0.1.roots.map(\.path) }))")
            return nil
        }
        let restoredRoots = loaded.write { $0.restoreDeletedRoots() }
        var header = savedHeader
        if loaded.read({ $0.fileDetail }) != fileDetail {
            guard fileDetail == .searchableFiles else { return nil }
            do {
                let mapping = try loaded.write { storage in
                    try storage.summarizeUnsearchableFiles {
                        if self.pastQuitDeadline { throw CancellationError() }
                    }
                }
                if let mapping { header.repair = header.repair?.remapped(mapping.position) }
            } catch {
                log.info("Cancelled conversion of the saved index")
                return nil
            }
        }
        return (loaded, header, restoredRoots)
    }

    /// Whether `journal` is the one kept now for every watched folder. What changed since a position can only be
    /// asked of the journal that recorded it.
    private func isKeptNow(_ journal: [String]?, _ config: IndexConfig) -> Bool {
        guard let current = self.journal(config.roots) else { return false }
        return current == journal
    }

    private func rebuild() {
        scanState.withLock { $0 = .scanning }
        let completed = scanAndSave()
        // A ready callback can immediately request the next scan.
        scanState.withLock { $0 = .idle }
        guard completed else { return }
        if watchesChanges, !watchingFailed { publish(.updating) }
        finishUpdates()
    }

    private func scanAndSave() -> Bool {
        guard let config else { return false }
        // Quitting: no full scan now (the next launch does it).
        if quitDeadline.withLock({ $0 != nil }) {
            interrupted = true
            return false
        }
        let previousEventID = lastEventID
        let previousPendingID = pendingEventID
        events.stop()
        let startEventID = FSEventsStream.currentEventID
        let scannedJournal = journal(config.roots)
        lastEventID = startEventID
        pendingEventID = startEventID
        discardQueuedWork()
        // Start listening from `startEventID` before scanning so changes during the scan buffer in `incoming`
        // instead of replaying from disk afterwards; a loss in this window is reported and waits like any later one.
        startWatching(config, replay: .monitoring)
        let fresh = IndexStore(fileDetail: fileDetail)
        fresh.write { $0.reserve(entries: IndexStore.estimatedEntries(under: config.roots)) }
        let scanner = IndexScanner(store: fresh, excluded: config.excluded, noiseFolders: config.noise, reads: reads) { [weak self] in
            self?.pastQuitDeadline == true
        }
        let roots = fresh.write { fresh in config.roots.map { (fresh.addRoot(path: $0, mtime: 0), $0) }.filter { $0.0 >= 0 } }
        publish(.scanning(items: 0))
        let progress = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        progress.schedule(deadline: .now() + 0.5, repeating: 0.5)
        let reporting = OSAllocatedUnfairLock(initialState: true)
        progress.setEventHandler { [weak self] in
            guard let self else { return }
            reporting.withLock { active in
                if active { self.onPhase?(.scanning(items: scanner.scannedCount)) }
            }
        }
        progress.resume()
        scanner.scan(roots.map { (id: $0.0, path: $0.1) }, threads: IndexScanner.maintenanceReaders, qos: .utility)
        progress.cancel()
        reporting.withLock { $0 = false }
        if scanner.isCancelled, pastQuitDeadline {
            events.stop()
            lastEventID = previousEventID
            pendingEventID = previousPendingID
            interrupted = true
            return false
        }
        fresh.write { fresh in fresh.aggregate() }
        repair = nil
        repairGeneration = UUID()
        store = fresh
        dirty = true
        lastEventID = startEventID
        followedJournal = scannedJournal
        savedExcluded = config.excluded
        // A finished scan answers a loss that was waiting; one that quitting cut short leaves it waiting.
        lossRecovery.reset()
        recoveryTimer = nil
        recoveryPoints.restart(at: startEventID)
        compactionScheduled = false
        onStore?(fresh)
        save()
        return true
    }

    private func startWatching(_ config: IndexConfig, replay: IndexEventInbox.Replay = .launch) {
        eventGeneration = UUID()
        let generation = eventGeneration
        incoming.reset(generation: generation, roots: config.roots, excluded: config.excluded,
                       waitingForHistory: watchesChanges, replay: replay)
        awaitingHistory = watchesChanges
        watchingFailed = false
        guard watchesChanges else { finishUpdates(); return }
        publish(.updating)
        events.handler = { [weak self] batch in self?.receive(batch, generation: generation) }
        let started = startEvents?(config.roots, lastEventID) ?? events.start(paths: config.roots, since: lastEventID)
        if !started {
            watchingFailed = true
            publish(.unavailable)
        }
    }

    private func discardQueuedWork() {
        pending.removeAll()
        hotFolders.removeAll()
        waitingTrees.removeAll()
        interrupted = false
    }

    private func finishUpdates() {
        guard pending.isEmpty, repair == nil, !interrupted, !lossRecovery.isWaiting,
              scanState.withLock({ $0 == .idle }) else { return }
        if watchingFailed { publish(.unavailable); return }
        guard !awaitingHistory else { return }
        publish(.ready)
    }

    private func reconfigure(_ config: IndexConfig, previous: Set<String>? = nil) {
        let old = previous ?? savedExcluded
        let rootsChanged = self.config.map { $0.roots != config.roots } ?? true
        self.config = config
        incoming.exclude(config.excluded)
        waitingTrees.exclude(config.excluded)
        guard let store else { return }
        if rootsChanged {
            log.info("Roots changed, full scan")
            rebuild()
            return
        }
        // A folder no longer excluded is read again: not one still excluded under another spelling, or inside a
        // folder that took its place in the list.
        let allowed = old.filter { !config.leavesOut($0) }.sorted()
        let emptied = emptyExcludedFolders(config, in: store)
        guard emptied || !allowed.isEmpty || old != config.excluded else { return }
        publish(.updating)
        defer { finishUpdates() }
        var pass = IndexRefreshPass()
        let reconciler = self.reconciler
        for path in allowed {
            if pass.interrupted || stopForQuit(&pass) { break }
            guard let read = store.read({ store in store.readThatIndexes(path) }) else { continue }
            _ = reconciler.refreshFolder(read.id, read.path, deep: read.deep, in: store, config: config, pass: &pass)
        }
        // Excluding a folder is how you make the index smaller: its entries leave memory soon, not once deletions
        // pile up or at the next periodic save.
        if emptied { scheduleCompaction() }
        let interrupted = pass.interrupted
        self.interrupted = interrupted
        if interrupted, rebuildPending {
            rebuild()
            return
        }
        if !interrupted { savedExcluded = config.excluded }
        markChanged(scheduleSave: !interrupted)
    }

    /// Empties every excluded folder that holds entries, and says whether one did. All of them are looked at, not
    /// only the newly excluded: reading a folder that was allowed again for a moment, cut short at quit, leaves
    /// entries behind in a folder that is excluded once more.
    private func emptyExcludedFolders(_ config: IndexConfig, in store: IndexStore) -> Bool {
        var emptied = false
        for path in config.excluded.sorted() {
            let removed = store.write { store in
                guard let id = store.lookup(path), store.isDirectory(id) else { return false }
                return store.emptyAndMarkUnread(id)
            }
            emptied = emptied || removed
        }
        return emptied
    }

    private func save(includeDeferred: Bool = true) {
        guard store != nil, config != nil else { return }
        // Until recovery begins, the saved marker covers the entire uncertain interval.
        if lossRecovery.isWaiting {
            if needsLossMarker { persist() }
            return
        }
        // Trees still waiting for quiet stay waiting: the checkpoint is held behind them, so the next launch replays
        // their changes, and quit's deadline goes to the folders people look at.
        releaseDueTrees()
        // Apply events already received first, as far as quit's deadline allows. If catching up stops partway through
        // a batch, `lastEventID` stays at the previous completed batch while keeping the folder updates already made,
        // so the next launch replays the interrupted batch without redoing the rest.
        while !pending.isEmpty, !interrupted {
            flush(includeDeferred: includeDeferred)
            if !includeDeferred { break }
        }
        compactIfScheduled()
        persist()
    }

    private func persist() {
        guard let config, let store, dirty || !FileManager.default.fileExists(atPath: config.file.path) else { return }
        let checkpointRepair = lossRecovery.isWaiting ? repairCoveringNewGap(in: store) : repair
        do {
            try IndexPersistence.save(store, eventID: lastEventID, journal: followedJournal ?? [],
                                      excluded: savedExcluded.sorted(), to: config.file, storage: config.storage, repair: checkpointRepair) {
                if self.quitDeadline.withLock({ $0 == 0 }) { throw CancellationError() }
            }
            dirty = false
            needsLossMarker = false
        } catch is CancellationError {
            // Retirement owns cleanup. The transaction has rolled back.
        } catch let failure as IndexDatabase.Failure where failure.isBusy {
            dirty = true
            schedulePendingSave(after: max(Self.minimumSaveRetryInterval, saveInterval))
        } catch {
            log.error("Could not save index: \(error.localizedDescription)")
            dirty = true
            schedulePendingSave(after: max(Self.minimumSaveRetryInterval, saveInterval))
        }
    }

    // MARK: - Live updates

    package func receive(_ batch: [FSEventsStream.Event]) {
        receive(batch, generation: nil)
    }

    private func receive(_ batch: [FSEventsStream.Event], generation: UUID?) {
        guard incoming.append(batch, generation: generation) else { return }
        queue.async { self.receivePendingEvents() }
    }

    private func receivePendingEvents() {
        guard let delivery = incoming.take(), delivery.generation == eventGeneration else { return }
        pendingEventID = max(pendingEventID, delivery.lastID)
        if delivery.historyDone { awaitingHistory = false }
        if let event = delivery.invalidation {
            log.info("Checking watched roots after incomplete history at event \(event.id), flags \(event.flags)")
            if let config { beginRepair(config) }
            return
        }
        if let loss = delivery.loss {
            waitToRecoverLostEvents(loss)
        } else if delivery.historyDone, !lossRecovery.isWaiting {
            lossRecovery.finishedReplay()
        }
        queueRefreshes(delivery)
    }

    private func waitToRecoverLostEvents(_ loss: IndexEventInbox.Loss) {
        let first = !lossRecovery.isWaiting
        if first {
            log.info("Filesystem events were lost; recovering once the reports stop")
            // The recovery that is coming replays or reads what changed in every tree, so the ones waiting for quiet
            // need no read of their own.
            waitingTrees.removeAll()
        }
        lossRecovery.reported(loss, now: now())
        if first {
            needsLossMarker = true
            dirty = true
            persist()
        }
        publish(.updating)
        scheduleRecovery()
    }

    private func scheduleRecovery() {
        let tick = now()
        guard !pastQuitDeadline, let interval = lossRecovery.delayNanoseconds(now: tick),
              let id = Self.armed(&recoveryTimer, interval: interval, tick: tick) else { return }
        after(interval) { [weak self] in self?.recoverLostEvents(id: id) }
    }

    private func recoverLostEvents(id: UUID) {
        guard recoveryTimer?.id == id else { return }
        recoveryTimer = nil
        guard quitDeadline.withLock({ $0 == nil }) else { return }
        // Asked before the last reports are heard, so nothing slow stands between hearing them and replacing the stream.
        let journalIsFollowed = watchesChanges && (config.map { isKeptNow(followedJournal, $0) } ?? false)
        // What arrived while the index was busy is dealt with first. A later report starts the wait again, and one
        // the journal cannot answer must be heard before the stream it came from is replaced.
        receivePendingEvents()
        guard lossRecovery.delayNanoseconds(now: now()) == 0 else { scheduleRecovery(); return }
        guard let config else { return }
        guard case .replay(let eventID) = lossRecovery.recovery(
            from: recoveryPoints, journalIsFollowed: journalIsFollowed) else {
            beginRepair(config)
            return
        }
        replayJournal(from: eventID, config)
    }

    private func repairCoveringNewGap(in store: IndexStore) -> IndexRepair {
        let journal = followedJournal ?? []
        guard let repair, repair.journal == journal else { return IndexRepair(journal: journal) }
        return repair.coveringNewGap(entryCount: store.read { $0.count })
    }

    /// Subscribe before comparing the roots. A launch after any committed batch replays from
    /// the saved position and resumes at its cursor in that same store.
    private func beginRepair(_ config: IndexConfig) {
        guard let store else { return }
        events.stop()
        discardQueuedWork()
        lossRecovery.reset()
        recoveryTimer = nil
        repairGeneration = UUID()
        lastEventID = FSEventsStream.currentEventID
        pendingEventID = lastEventID
        followedJournal = journal(config.roots)
        let progress = repairCoveringNewGap(in: store)
        log.info("Starting in-place index repair across \(config.roots.count) roots at entry \(progress.nextEntry)")
        repair = progress
        recoveryPoints.restart(at: lastEventID)
        startWatching(config, replay: .monitoring)
        dirty = true
        persist()
        scheduleRepair(after: 0)
    }

    private func continueRepair() {
        guard !shouldStopRefresh, !lossRecovery.isWaiting, repair != nil else { return }
        noticeMountedVolumes()
        guard let config, let store, var progress = repair else { return }
        if !watchingFailed { publish(.updating) }
        let started = DispatchTime.now().uptimeNanoseconds
        let batch = progress.batch(in: store, config: config)
        var pass = IndexRefreshPass()
        let next = reconciler.repair(batch, in: store, config: config, pass: &pass)
        progress.advance(to: next, in: batch)
        dirty = true
        if pass.changes.hasChanges { onChange?(pass.changes) }
        if !pass.interrupted, store.read({ progress.isFinished(entryCount: $0.count) }) {
            repair = nil
            persist()
            log.info("Finished in-place index repair through entry \(progress.nextEntry)")
            finishUpdates()
        } else {
            repair = progress
            if pass.interrupted {
                persist()
                guard !shouldStopRefresh else { return }
                if store.read({ $0.capacityExceeded }) { publish(.unavailable); return }
                scheduleRepair(after: IndexLossRecovery.quietInterval)
            } else {
                schedulePendingSave(after: saveInterval)
                let elapsed = DispatchTime.now().uptimeNanoseconds - started
                scheduleRepair(after: batch.pause(afterNanoseconds: elapsed))
            }
        }
    }

    private func scheduleRepair(after delay: TimeInterval) {
        let generation = repairGeneration
        queue.asyncAfter(deadline: .now() + delay, qos: .utility, flags: .enforceQoS) { [weak self] in
            guard let self, self.repairGeneration == generation else { return }
            self.continueRepair()
        }
    }

    /// Starts the event stream over from before the loss. What was applied since is replayed with what was lost,
    /// and reading a folder again is harmless. The index is complete only as far as the replay starts until the
    /// replay has been applied, so the checkpoint goes back there and the index is saved that way at once.
    private func replayJournal(from eventID: UInt64, _ config: IndexConfig) {
        log.info("Recovering lost events from the journal since \(eventID)")
        lastEventID = eventID
        pendingEventID = eventID
        recoveryPoints.returned(to: eventID)
        lossRecovery.startedReplay()
        startWatching(config, replay: .monitoring)
        guard !watchingFailed else {
            // Nothing will be replayed.
            beginRepair(config)
            return
        }
        // Commit the rewind with any outstanding changes. A checkpoint alone touches no column blocks.
        dirty = true
        save()
        if repair != nil {
            repairGeneration = UUID()
            scheduleRepair(after: 0)
        }
    }

    private func queueRefreshes(_ delivery: IndexEventInbox.Delivery) {
        noticeMountedVolumes()
        let nowNs = now()
        hotFolders.prune(now: nowNs)
        var queued = false
        var hasFastFolder = false
        let trees = waitingTreeRoots(for: delivery.folders.keys)
        for (path, refresh) in delivery.folders {
            if let config, config.leavesOut(path) { continue }
            let eventID = delivery.folderEventIDs[path] ?? delivery.lastID
            if let root = trees[path] {
                guard !lossRecovery.isWaiting else { continue }
                waitingTrees.insert(.init(path: path, refresh: refresh, firstEventID: eventID), root: root, now: nowNs)
                queued = true
                continue
            }
            pending.insert(path, refresh, eventID: eventID)
            queued = true
            if !isHot(path: path, now: nowNs) {
                hasFastFolder = true
            }
        }
        if queued, !pastQuitDeadline {
            interrupted = false
        }
        if pending.count > IndexEventInbox.defaultFolderLimit {
            pending.collapse(roots: config?.roots ?? [], limit: IndexEventInbox.defaultFolderLimit)
        }
        scheduleWaitingTrees()
        if !pending.isEmpty {
            publish(.updating)
            if hasFastFolder {
                scheduleFlush()
            } else {
                scheduleDeferredFlush()
            }
        } else {
            if !interrupted { advanceCheckpoint(to: pendingEventID) }
            finishUpdates()
        }
    }

    private func scheduleFlush() {
        guard !hotFolders.flushScheduled else { return }
        hotFolders.flushScheduled = true
        queue.asyncAfter(deadline: .now() + hotFolders.fastInterval, qos: .utility, flags: .enforceQoS) { [weak self] in
            guard let self else { return }
            self.hotFolders.flushScheduled = false
            self.flush(includeDeferred: false)
        }
    }

    /// The remaining requests have already waited for the debounce. Yield the serial queue
    /// between batches so that quit, configuration changes and new events get a turn.
    private func scheduleNextBatch() {
        guard !nextBatchScheduled else { return }
        nextBatchScheduled = true
        queue.async { [weak self] in
            guard let self else { return }
            self.nextBatchScheduled = false
            self.flush()
        }
    }

    private func scheduleDeferredFlush() {
        guard !hotFolders.deferredFlushScheduled else { return }
        hotFolders.deferredFlushScheduled = true
        queue.asyncAfter(deadline: .now() + hotFolders.deferredDelay, qos: .utility, flags: .enforceQoS) { [weak self] in
            guard let self else { return }
            self.hotFolders.deferredFlushScheduled = false
            self.flush(includeDeferred: true)
        }
    }

    private func flush(includeDeferred: Bool = false) {
        defer {
            scheduleWaitingTrees()
            finishUpdates()
        }
        // What was queued before a volume was mounted is not read on it either.
        noticeMountedVolumes()
        guard let config, let store, !pending.isEmpty else { return }
        let nowNs = now()
        hotFolders.prune(now: nowNs)
        let entries = pending.sortedEntries()
        let targetEventID = pendingEventID
        pending.removeAll()
        var pass = IndexRefreshPass()
        let reconciler = self.reconciler
        let wholesale = store.read { storage in Set(config.noise.compactMap { storage.lookup($0) }) }
        var setAside: [IndexRefreshTree.Entry] = []
        var deferredDeep: Set<String> = []
        var changed = false
        var processed = 0
        for (index, entry) in entries.enumerated() {
            let path = entry.path
            let refresh = entry.refresh
            if pass.interrupted || stopForQuit(&pass) {
                restoreUnfinished(entries[index...])
                break
            }
            if pass.covers(path) { continue }
            if config.leavesOut(path) { continue }
            if !includeDeferred, isHot(path: path, now: nowNs) || Self.isCovered(path, by: deferredDeep) {
                pending.insert(path, refresh, eventID: entry.firstEventID)
                if refresh.isDeep { deferredDeep.insert(path) }
                continue
            }
            // The folder may be new: refresh the nearest ancestor we already know about.
            let resolved: (id: Int32, path: String, inWaitingTree: Bool)? = store.read { storage in
                guard let nearest = storage.nearestFolder(to: path) else { return nil }
                return (nearest.id, nearest.path, storage.waitingTree(holding: nearest.id, wholesale: wholesale) != nil)
            }
            guard let (id, target, inWaitingTree) = resolved else { continue }
            if pass.covers(target) { continue }
            // Many vanished paths can resolve to one surviving parent. A complete listing
            // already answered each of those requests without consuming another batch slot.
            if pass.hasListedFull(id), !pass.hasFailed(target), target != path || !refresh.isDeep { continue }
            if !includeDeferred, target != path, !pass.hasListedFull(id), isHot(path: target, now: nowNs) || Self.isCovered(target, by: deferredDeep) {
                pending.insert(path, refresh, eventID: entry.firstEventID)
                if refresh.isDeep { deferredDeep.insert(path) }
                continue
            }
            if processed == Self.foldersPerFlush {
                restoreUnfinished(entries[index...])
                scheduleNextBatch()
                break
            }
            processed += 1
            let metBefore = pass.setAside.count
            // A tree released for reading is read whole; any other deep read leaves the trees below it waiting.
            if reconciler.refreshFolder(id, target, deep: refresh.isDeep && target == path,
                                        names: target == path ? refresh.names : nil, settingTreesAside: !inWaitingTree,
                                        in: store, config: config, pass: &pass) { changed = true }
            setAside += pass.setAside[metBefore...].map {
                .init(path: $0, refresh: .directory(deep: true), firstEventID: entry.firstEventID)
            }
            if pass.interrupted {
                restoreUnfinished(entries[index...])
                break
            }
            if !pass.hasFailed(target) {
                hotFolders.markHot(path: path, target: target, deep: refresh.isDeep && target == path, now: now())
            }
        }
        let interrupted = pass.interrupted
        self.interrupted = interrupted
        if interrupted, rebuildPending {
            rebuild()
            return
        }
        // A tree a deep read left waiting waits like any other, unless this pass went on to read it whole or a
        // recovery is coming: a replay delivers the event behind this read again, and a rebuild reads everything.
        if !lossRecovery.isWaiting {
            let tick = now()
            for entry in setAside where !pass.covers(entry.path) {
                waitingTrees.insert(entry, root: entry.path, now: tick)
            }
        }
        if !interrupted {
            advanceCheckpoint(to: targetEventID)
        }
        if !interrupted, !pending.isEmpty {
            scheduleDeferredFlush()
        }
        // A rename inside a summarized folder can change scoped results without changing any saved totals.
        if changed { markChanged(pass.changes, scheduleSave: pass.nonNoiseChanged && !interrupted) }
        else if pass.changes.hasChanges { onChange?(pass.changes) }
    }

    private func restoreUnfinished(_ remaining: ArraySlice<IndexRefreshTree.Entry>) {
        for entry in remaining {
            pending.insert(entry.path, entry.refresh, eventID: entry.firstEventID)
        }
    }

    /// The tree each path waits in, for the paths that lie in one.
    private func waitingTreeRoots(for paths: some Collection<String>) -> [String: String] {
        guard let store, !paths.isEmpty else { return [:] }
        let configured = config?.noise ?? []
        return store.read { storage in
            let wholesale = Set(configured.compactMap { storage.lookup($0) })
            var roots: [String: String] = [:]
            // A burst touches many folders under few parents, and everything below a folder inside a tree is in it.
            var insideTree: [String: String] = [:]
            for path in paths {
                let parent = IndexRefresh.splitPath(path).parent
                if let root = insideTree[parent] {
                    roots[path] = root
                    continue
                }
                guard let nearest = storage.nearestFolder(to: path),
                      let tree = storage.waitingTree(holding: nearest.id, wholesale: wholesale) else { continue }
                let root = storage.path(of: tree)
                roots[path] = root
                if root != path { insideTree[parent] = root }
            }
            return roots
        }
    }

    private func advanceCheckpoint(to eventID: UInt64) {
        let firstPending = [pending.minEventID, waitingTrees.minEventID].compactMap { $0 }.min()
        let completed = firstPending.map { min(eventID, $0 - 1) } ?? eventID
        lastEventID = max(lastEventID, completed)
        recoveryPoints.reached(lastEventID, now: now())
    }

    /// Trees whose wait is over join the pending queue, which then holds the checkpoint behind them.
    private func releaseDueTrees() {
        let due = waitingTrees.takeDue(now: now())
        guard !due.isEmpty else { return }
        for entry in due {
            pending.insert(entry.path, entry.refresh, eventID: entry.firstEventID)
        }
        publish(.updating)
    }

    private func scheduleWaitingTrees() {
        let tick = now()
        guard !pastQuitDeadline, let interval = waitingTrees.delayNanoseconds(now: tick),
              let id = Self.armed(&treesTimer, interval: interval, tick: tick) else { return }
        after(interval) { [weak self] in self?.readDueTrees(id: id) }
    }

    /// Arms `timer` to fire `interval` after `tick` unless it already fires by then; the new timer's identity if so.
    private static func armed(_ timer: inout (id: UUID, deadline: UInt64)?, interval: UInt64, tick: UInt64) -> UUID? {
        let deadline = tick.saturatingAdd(interval)
        if let timer, timer.deadline <= deadline { return nil }
        let id = UUID()
        timer = (id, deadline)
        return id
    }

    /// Timers run at the queue's own priority, like the rest of the index's background work.
    private func after(_ interval: UInt64, _ work: @escaping @Sendable () -> Void) {
        let delay = Double(interval) / 1_000_000_000
        if let schedule {
            schedule(delay) { [weak self] in self?.queue.async(execute: work) }
        } else {
            queue.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    private func readDueTrees(id: UUID) {
        guard treesTimer?.id == id else { return }
        treesTimer = nil
        releaseDueTrees()
        flush()
    }

    private func isHot(path: String, now: UInt64) -> Bool { hotFolders.isHot(path: path, now: now) }
    private static func isCovered(_ path: String, by roots: Set<String>) -> Bool {
        IndexHotFolders.isCovered(path, by: roots)
    }

    /// Bursts of directory replacements can still leave deleted rows. The cursor moves with
    /// their surviving neighbors, so repeated event loss cannot defer reclamation indefinitely.
    static let minimumDeletedForCompaction = 50_000
    private static let deletedFractionDenominator = 4

    private func compactIfNeeded() {
        guard let store else { return }
        let (total, deleted) = store.read { ($0.count, $0.deletedCount()) }
        guard deleted >= Self.minimumDeletedForCompaction,
              deleted * Self.deletedFractionDenominator >= total else { return }
        compact()
    }

    /// Compacting copies the whole index, so edits that reach the worker close together share one.
    private func scheduleCompaction() {
        guard !compactionScheduled else { return }
        compactionScheduled = true
        after(IndexQuietWait.nanoseconds(Self.compactionDelay)) { [weak self] in self?.compactIfScheduled() }
    }

    /// A save compacts first when one is due, so the file it writes is already the smaller index.
    private func compactIfScheduled() {
        guard compactionScheduled else { return }
        compactionScheduled = false
        compact()
    }

    private func compact() {
        guard let store else { return }
        let (total, deleted) = store.read { ($0.count, $0.deletedCount()) }
        guard deleted > 0 else { return }
        do {
            let (fresh, mapping) = try store.read { storage in
                try storage.compacted { if shouldStopRefresh { throw CancellationError() } }
            }
            guard !shouldStopRefresh else { return }
            repair = repair?.remapped(mapping.position)
            self.store = fresh
            dirty = true
            onStore?(fresh)
            log.info("Compacted index: \(total) → \(fresh.read { $0.count }) entries")
        } catch {
            // The published store and repair cursor still belong to each other.
            log.info("Cancelled index compaction")
        }
    }

    private func markChanged(_ changes: IndexChanges = .all, scheduleSave: Bool = true) {
        dirty = true
        onChange?(changes)
        if scheduleSave { schedulePendingSave(after: saveInterval) }
    }

    private func schedulePendingSave(after delay: TimeInterval) {
        guard !saveScheduled, delay.isFinite, quitDeadline.withLock({ $0 == nil }) else { return }
        saveScheduled = true
        after(IndexQuietWait.nanoseconds(max(0, delay))) { [weak self] in
            guard let self else { return }
            self.saveScheduled = false
            self.compactIfNeeded()
            self.save(includeDeferred: false)
        }
    }
}
