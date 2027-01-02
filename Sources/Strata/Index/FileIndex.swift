import AppKit
import os
import UniformTypeIdentifiers

extension Notification.Name {
    /// Entries or sizes changed (posted at most a few times per second).
    package static let indexDidChange = Notification.Name("StrataIndexDidChange")
    package static let indexPhaseDidChange = Notification.Name("StrataIndexPhaseDidChange")
    /// The index was turned on or off (`FileIndex.isOn`), and has acted on it.
    package static let indexDidSwitch = Notification.Name("StrataIndexDidSwitch")
}

/// The app's view of the file index: instant folder sizes and search across the home folder and Applications.
@MainActor package final class FileIndex {
    package static let shared = FileIndex(storage: .shared, copies: .live, preferences: .shared)

    package enum FolderSizeLookup: Sendable, Equatable {
        /// The index owns this folder and has its current total.
        case indexed(FolderSize)
        /// The index owns this folder, but its total isn't readable on this frame (the saved index is still loading,
        /// a newly allowed or created folder is being scanned, or a writer holds the lock). Callers wait for
        /// `.indexDidChange` rather than starting a competing `FolderSizer` walk.
        case pending
        /// The folder is outside the index (another disk, `/tmp`, an excluded folder, or an unstarted index), or in
        /// it without having been read (one that is only in the cloud, or could not be read): it has no total.
        case unindexed
    }

    /// Where it's saved, which it leaves out like its environment's server and container copies and clipboard staging.
    private let storage: SecureStorage.Context
    private let copies: CopyProviders
    /// Whose list of excluded folders it follows (Settings ▸ Search & Index).
    package let preferences: Prefs
    /// The folders it indexes when not the home folder and Applications (independent indexes in tests).
    private let folders: (home: URL, applications: URL)?
    private var exclusionsObserver: NSObjectProtocol?
    private var switchObserver: NSObjectProtocol?
    /// Whether the index is turned on (Settings ▸ Search & Index). Off, nothing is indexed, watched or kept.
    package private(set) var isOn: Bool
    /// The app asked for the index (`start`): from then on, turning it on starts it.
    private var wanted = false
    /// Counts the workers there have been. What an earlier one still reports is never taken for the index now.
    private var run = 0
    private let makeWorker: @MainActor () -> IndexWorker
    /// The folders you excluded: as saved and as views spell them, and where they really are once that is known. A
    /// list written outside Settings can name one through a link, which the worker follows (`currentConfig`).
    private var chosen = IndexExcludedFolders()
    private var resolvingChosen: Task<Void, Never>?
    /// Where chosen folders really are: asked of their disks, with a deadline.
    private let realPaths: @Sendable ([URL]) async -> [String]
    private let mountedVolumes: IndexMountedVolumes.Reader

    package init(storage: SecureStorage.Context, copies: CopyProviders, preferences: Prefs, store: IndexStore? = nil,
                 configuredRoots: [String] = [], excludedPaths: Set<String> = [], started: Bool = false,
                 folders: (home: URL, applications: URL)? = nil,
                 realPaths: @escaping @Sendable ([URL]) async -> [String] = { await IndexExclusions.realPaths($0) },
                 mountedVolumes: @escaping IndexMountedVolumes.Reader = IndexMountedVolumes.inside,
                 makeWorker: @escaping @MainActor () -> IndexWorker = { IndexWorker() }) {
        self.storage = storage
        self.copies = copies
        self.store = store
        self.configuredRoots = Self.shortPaths(configuredRoots)
        self.storeRoots = Self.shortPaths(store?.tryRead { $0.roots.map(\.path) } ?? [])
        // Property observers do not run for what an initializer sets.
        leftOut = (Self.shortPaths(excludedPaths), [])
        excluded = IndexExcludedFolders(leftOut.byConfiguration)
        self.started = started
        self.preferences = preferences
        self.folders = folders
        self.realPaths = realPaths
        self.mountedVolumes = mountedVolumes
        self.makeWorker = makeWorker
        isOn = preferences.indexesFiles
        canImportPreviousIndex = isOn
        chosen = IndexExcludedFolders(spelledChoices())
        resolveChosen()
        // Preferences post on the main actor; answering at once keeps sizes in step with the list.
        exclusionsObserver = preferences.notifications.addObserver(forName: .indexExclusionsChanged, object: preferences,
                                                                   queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { self?.exclusionsChanged() }
        }
        switchObserver = preferences.notifications.addObserver(forName: .indexSwitched, object: preferences,
                                                               queue: nil) { [weak self] _ in
            MainActor.assumeIsolated { self?.switched() }
        }
    }

    isolated deinit {
        resolvingChosen?.cancel()
        if let exclusionsObserver { preferences.notifications.removeObserver(exclusionsObserver) }
        if let switchObserver { preferences.notifications.removeObserver(switchObserver) }
    }

    package private(set) var phase: IndexWorker.Phase = .loading
    private var store: IndexStore?
    /// The worker of the index now: made when first needed, and let go for good when the index is turned off.
    private var worker: IndexWorker?
    private var started = false
    private var canImportPreviousIndex: Bool
    /// The configuration being worked out away from the main thread, before the worker starts or takes it.
    private var configuring: Task<Void, Never>?
    private var pendingConfigCount = 0
    private var configuredRoots: [String] = []
    private var storeRoots: [String] = []
    private var pendingLookupPaths: Set<String> = []
    private var lockRetryScheduled = false
    private var changePosted = false
    private var pendingChanges = IndexChanges()
    package nonisolated static let changesKey = "changes"

    package var isReady: Bool { store != nil }

    /// Whether the index is reading everything it covers, or what a changed list has just allowed: a folder it
    /// holds without having read it is then one it is about to read. While it only applies changes, such a folder is
    /// one it could not read, or one that is only in the cloud, and stays as it is.
    private var isReadingWhatItCovers: Bool {
        guard started else { return false }
        if pendingConfigCount > 0 { return true }
        switch phase {
        case .loading, .scanning:
            return true
        case .updating, .ready, .unavailable:
            return false
        }
    }

    private var isActivelyUpdating: Bool {
        guard started else { return false }
        if pendingConfigCount > 0 { return true }
        switch phase {
        case .loading, .scanning, .updating:
            return true
        case .ready, .unavailable:
            return false
        }
    }

    /// Starts the index if it is turned on. Turned off, an index saved before is removed, and turning it on later
    /// starts it.
    package func start() {
        wanted = true
        if isOn { begin() } else { removeSavedIndex() }
    }

    private func begin() {
        guard !started else { return }
        started = true
        syncPendingScope()
        pendingConfigCount += 1
        run += 1
        let run = run, worker = currentWorker
        worker.onStore = { [weak self] store in DispatchQueue.main.async { self?.take(store, from: run) } }
        worker.onPhase = { [weak self] phase in DispatchQueue.main.async { self?.take(phase, from: run) } }
        worker.onChange = { [weak self] changes in DispatchQueue.main.async { self?.take(changes, from: run) } }
        worker.onMountedVolumes = { [weak self] volumes in DispatchQueue.main.async { self?.take(mounted: volumes, from: run) } }
        let previous = configuring
        configuring = Task { [weak self] in
            // An index turned off just before is gone, with its saved file, before this one starts.
            await previous?.value
            guard let self, self.run == run else { return }
            let config = await currentConfig()
            guard self.run == run else { return }
            adopt(config)
            worker.start(config, importingPreviousIndex: canImportPreviousIndex) { [weak self] in
                DispatchQueue.main.async { self?.finishConfigUpdate(of: run) }
            }
        }
    }

    /// Turns the index off. Its worker ends for good and takes the saved index with it; what is held of the index
    /// here is let go at once, and nothing that worker still reports is taken.
    private func end() {
        guard started else { return }
        started = false
        run += 1
        let retiring = worker
        retiring?.invalidateGeneratedSearches()
        worker = nil
        store = nil
        storeRoots = []
        lastItemCount = 0
        pendingConfigCount = 0
        pendingLookupPaths.removeAll()
        leftOut.asMountedVolumes = []
        phase = .loading
        let storage = storage, previous = configuring
        configuring = Task {
            await previous?.value
            await Self.retire(retiring, removingIndexIn: storage)
        }
    }

    /// Startup with indexing off retires the saved formats without resolving roots or walking folders.
    private func removeSavedIndex() {
        let storage = storage, previous = configuring
        configuring = Task {
            await previous?.value
            await Self.retire(nil, removingIndexIn: storage)
        }
    }

    @concurrent nonisolated private static func retire(_ worker: IndexWorker?, removingIndexIn storage: SecureStorage.Context) async {
        let file = storage.url(IndexPersistence.cacheName)
        guard let worker else {
            IndexPersistence.remove(file)
            IndexPersistence.removeSuperseded(in: storage)
            return
        }
        await withCheckedContinuation { done in worker.retire(removing: file) { done.resume() } }
    }

    /// Waits until the index has taken what was asked of it so far: started, turned off or on, its settings changed.
    package func settled() async {
        await configuring?.value
    }

    /// Turns the index on or off, as the switch in Settings does. It acts even when the preference already says so,
    /// as one changed outside Strata does while the index here still runs.
    package func turn(on: Bool) {
        preferences.indexesFiles = on
        if isOn != on { switched() }
    }

    /// The switch in Settings changed. Views are told at once: with the index off they show no size until asked.
    /// What follows the index, as searches and the content index do, hears of it last, once the index has acted.
    private func switched() {
        let wasOn = isOn
        isOn = preferences.indexesFiles
        guard isOn != wasOn else { return }
        canImportPreviousIndex = false
        if !isOn { end() } else if wanted { begin() }
        NotificationCenter.default.post(name: .indexPhaseDidChange, object: self)
        publishChangesNow(.all)
        NotificationCenter.default.post(name: .indexDidSwitch, object: self)
    }

    private var currentWorker: IndexWorker {
        if let worker { return worker }
        let made = makeWorker()
        worker = made
        return made
    }

    private func take(_ store: IndexStore, from run: Int) {
        if run == self.run { receiveStore(store) }
    }

    private func take(_ phase: IndexWorker.Phase, from run: Int) {
        if run == self.run { setPhase(phase) }
    }

    private func take(_ changes: IndexChanges, from run: Int) {
        if run == self.run { changed(changes) }
    }

    /// The volumes the worker found mounted inside the folders it covers, and leaves out: views take what is on
    /// one for another disk's. The change the worker reports next has them ask again.
    private func take(mounted volumes: Set<String>, from run: Int) {
        if run == self.run { leftOut.asMountedVolumes = Self.shortPaths(volumes) }
    }

    /// What the worker is about to index, in the spellings views use.
    private func adopt(_ config: IndexConfig) {
        configuredRoots = Self.shortPaths(config.roots)
        leftOut.byConfiguration = Self.shortPaths(config.excluded)
    }

    /// Re-evaluates what may be indexed (after Full Disk Access changes, a protected folder was opened or the excluded
    /// folders changed). Each takes its turn after the start and earlier ones and reads the settings when its turn
    /// comes, so the worker gets them in order and the last one leaves the latest settings.
    package func refreshConfig() {
        guard started else { return }
        syncPendingScope()
        pendingConfigCount += 1
        let run = run, worker = currentWorker
        let previous = configuring
        configuring = Task { [weak self] in
            await previous?.value
            guard let self, self.run == run else { return }
            let config = await currentConfig()
            guard self.run == run else { return }
            adopt(config)
            worker.update(config) { [weak self] in
                DispatchQueue.main.async { self?.finishConfigUpdate(of: run) }
            }
        }
    }

    private var lastItemCount = 0
    /// Number of entries, including ones deleted since the last full scan.
    package var itemCount: Int {
        if let count = store?.tryRead({ $0.count }) { lastItemCount = count }
        return lastItemCount
    }

    /// Takes its turn after the settings changes before it, and those after it wait for it.
    package func rebuild() {
        guard started else { return }
        let run = run, worker = currentWorker
        let previous = configuring
        configuring = Task { [weak self] in
            await previous?.value
            if self?.run == run { worker.rebuildNow() }
        }
    }

    package func saveNow() {
        guard started else { return }
        worker?.saveNow()
    }

    package func saveWhenIdle() {
        guard started else { return }
        worker?.saveWhenIdle()
    }

    package func receiveStore(_ store: IndexStore) {
        self.store = store
        if let roots = store.tryRead({ $0.roots.map(\.path) }) {
            storeRoots = Self.shortPaths(roots)
        }
        publishChangesNow(.all)
    }

    package func setPhase(_ phase: IndexWorker.Phase) {
        let changedPhase = self.phase != phase
        self.phase = phase
        if changedPhase {
            NotificationCenter.default.post(name: .indexPhaseDidChange, object: self)
        }
        resolvePendingLookupsIfIdle()
    }

    private func finishConfigUpdate(of run: Int) {
        guard run == self.run else { return }
        pendingConfigCount = max(0, pendingConfigCount - 1)
        resolvePendingLookupsIfIdle()
    }

    private func resolvePendingLookupsIfIdle() {
        guard !isActivelyUpdating, !pendingLookupPaths.isEmpty else { return }
        postPendingChanges()
    }

    package func changed(_ changes: IndexChanges = .all) {
        pendingChanges.formUnion(changes)
        guard !changePosted else { return }
        changePosted = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            self.changePosted = false
            self.postPendingChanges()
        }
    }

    private func publishChangesNow(_ changes: IndexChanges = .all) {
        pendingChanges.formUnion(changes)
        postPendingChanges()
    }

    private func postPendingChanges() {
        let resolved = takeResolvedPendingLookupChanges()
        if resolved.retryNeeded { scheduleLockRetry() }
        pendingChanges.formUnion(resolved.changes)
        let changes = pendingChanges
        guard changes.hasChanges else { return }
        pendingChanges = IndexChanges()
        NotificationCenter.default.post(name: .indexDidChange, object: self, userInfo: [Self.changesKey: changes])
    }

    private func recordPendingLookup(_ path: String, retryLock: Bool = false) {
        pendingLookupPaths.insert(path)
        if retryLock { scheduleLockRetry() }
    }

    private func scheduleLockRetry() {
        guard !lockRetryScheduled, !pendingLookupPaths.isEmpty else { return }
        lockRetryScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self else { return }
            self.lockRetryScheduled = false
            guard !self.pendingLookupPaths.isEmpty else { return }
            self.postPendingChanges()
        }
    }

    private func takeResolvedPendingLookupChanges() -> (changes: IndexChanges, retryNeeded: Bool) {
        guard !pendingLookupPaths.isEmpty else { return (IndexChanges(), false) }
        guard let store else {
            guard !isActivelyUpdating else { return (IndexChanges(), false) }
            var changes = IndexChanges()
            for path in pendingLookupPaths {
                changes.insert(path, descendants: true, affectsCapacity: false)
            }
            pendingLookupPaths.removeAll()
            return (changes, false)
        }
        var readRoots: [String]?
        let resolvedPaths = store.tryRead { store -> [String] in
            if storeRoots.isEmpty, !store.roots.isEmpty {
                readRoots = Self.shortPaths(store.roots.map(\.path))
            }
            return pendingLookupPaths.filter { lookupStatus(for: $0, in: store) != .pending }
        }
        if let readRoots { storeRoots = readRoots }
        guard let resolvedPaths else {
            return (IndexChanges(), true)
        }
        var changes = IndexChanges()
        for path in resolvedPaths {
            pendingLookupPaths.remove(path)
            changes.insert(path, descendants: true, affectsCapacity: false)
        }
        return (changes, false)
    }

    // MARK: - Queries

    /// Whether the index owns `url`, is still working on it, or leaves it to `FolderSizer`.
    package func folderSizeLookup(_ url: URL) -> FolderSizeLookup {
        let path = url.lexicallyStandardized.path
        guard let store else {
            if isActivelyUpdating, isWithinConfiguredScope(path) {
                recordPendingLookup(path)
                return .pending
            }
            return .unindexed
        }
        var readRoots: [String]?
        let lookup = store.tryRead { store -> FolderSizeLookup in
            if storeRoots.isEmpty, !store.roots.isEmpty {
                readRoots = Self.shortPaths(store.roots.map(\.path))
            }
            return lookupStatus(for: path, in: store)
        }
        if let readRoots { storeRoots = readRoots }
        if let lookup {
            switch lookup {
            case .indexed(let size):
                pendingLookupPaths.remove(path)
                return .indexed(size)
            case .pending:
                recordPendingLookup(path)
                return .pending
            case .unindexed:
                pendingLookupPaths.remove(path)
                return .unindexed
            }
        }
        if isWithinIndexedScope(path) {
            recordPendingLookup(path, retryLock: true)
            return .pending
        }
        return .unindexed
    }

    private func lookupStatus(for path: String, in store: borrowing IndexStore.Storage) -> FolderSizeLookup {
        guard !isExcluded(path) else { return .unindexed }
        if let id = store.lookupScope(path) {
            guard store.isDirectory(id), store.flags[Int(id)] & IndexStore.Flag.symlink == 0, !isExcludedLocked(store, id) else {
                return .unindexed
            }
            // A folder the index holds without having read it has no total: zero would be a guess.
            if isUnreadLocked(store, id) {
                return isReadingWhatItCovers ? .pending : .unindexed
            }
            return .indexed(Self.folderSize(id, in: store))
        }
        if pendingConfigCount > 0, isWithinConfiguredScope(path) {
            return .pending
        }
        if isActivelyUpdating,
           let ancestor = nearestAncestor(of: path, in: store),
           store.isDirectory(ancestor),
           store.flags[Int(ancestor)] & IndexStore.Flag.symlink == 0,
           !isExcludedLocked(store, ancestor),
           isUnreadLocked(store, ancestor) {
            return .pending
        }
        return .unindexed
    }

    private func nearestAncestor(of path: String, in store: borrowing IndexStore.Storage) -> Int32? {
        guard isWithinIndexedScope(path) else { return nil }
        var current = IndexRefresh.splitPath(path).parent
        while !current.isEmpty {
            if let id = store.lookupScope(current) { return id }
            if current == "/" { break }
            current = IndexRefresh.splitPath(current).parent
        }
        return nil
    }

    private static func folderSize(_ id: Int32, in store: borrowing IndexStore.Storage) -> FolderSize {
        let total = store.sizes[Int(id)]
        return FolderSize(bytes: total.bytes, files: Int(total.files), allocatedBytes: total.allocated,
                          allocationComplete: store.flags[Int(id)] & IndexStore.Flag.unknownAllocation == 0)
    }

    /// Total size and file count of a folder, if it's currently readable from the index.
    package func folderSize(_ url: URL) -> FolderSize? {
        guard let store else { return nil }
        let path = url.lexicallyStandardized.path
        var readRoots: [String]?
        let result = store.tryRead { store -> FolderSize? in
            if storeRoots.isEmpty, !store.roots.isEmpty {
                readRoots = Self.shortPaths(store.roots.map(\.path))
            }
            guard let id = store.lookupScope(path), store.isDirectory(id), !isExcludedLocked(store, id) else { return nil }
            if isActivelyUpdating, isUnreadLocked(store, id) { return nil }
            return Self.folderSize(id, in: store)
        } ?? nil
        if let readRoots { storeRoots = readRoots }
        return result
    }

    /// Sizes of every indexed subfolder of `folder`, by path, from one walk of its children (looking each up by path
    /// re-walks the sibling list every time).
    package func childFolderSizes(_ folder: URL) -> [String: FolderSize] {
        guard let store else { return [:] }
        let base = folder.lexicallyStandardized.path
        return store.tryRead { store -> [String: FolderSize] in
            guard let id = store.lookupScope(base) else { return [:] }
            var sizes: [String: FolderSize] = [:]
            let prefix = base == "/" ? "/" : base + "/"
            store.forEachChild(of: id) { child in
                guard store.isDirectory(child), !isExcludedLocked(store, child), !isUnreadLocked(store, child) else { return }
                sizes[prefix + store.name(child)] = Self.folderSize(child, in: store)
            }
            return sizes
        } ?? [:]
    }

    /// Excluded folders are present as entries but never descended into, so their size would read as zero.
    private func isExcludedLocked(_ store: borrowing IndexStore.Storage, _ id: Int32) -> Bool {
        guard store.firstChild[Int(id)] < 0, store.sizes[Int(id)].bytes == 0 else { return false }
        let path = PathSpelling.short(store.path(of: id))
        return excluded.contains(path) || chosen.contains(path)
    }

    /// Whether the index leaves `path` out: what the worker excludes, and the folders you excluded even before the
    /// worker has taken them.
    private func isExcluded(_ path: String) -> Bool {
        excluded.covers(path) || chosen.covers(path)
    }

    private func isUnreadLocked(_ store: borrowing IndexStore.Storage, _ id: Int32) -> Bool {
        store.parent[Int(id)] >= 0 && store.firstChild[Int(id)] < 0 && store.sizes[Int(id)].bytes == 0
            && (store.flags[Int(id)] & IndexStore.Flag.unreadDirectory != 0)
    }

    /// Whether the index holds the folder at `path` without having read it, and is not about to: one that is only
    /// in the cloud, which a walk would have its provider fetch, or one that could not be read, which a walk could
    /// not read either.
    private func holdsUnread(_ path: String) -> Bool {
        // What the index leaves out is outside it, and measured as before; what it is about to read waits for it.
        guard let store, !isReadingWhatItCovers, !isExcluded(path) else { return false }
        let unread = store.tryRead { store in store.lookupScope(path).map { isUnreadLocked(store, $0) } ?? false }
        if let unread { return unread }
        // A writer holds the index: no walk is started on a guess, and the folder is asked about again after it.
        guard isWithinIndexedScope(path) else { return false }
        recordPendingLookup(path, retryLock: true)
        return true
    }

    private func isWithinConfiguredScope(_ path: String) -> Bool {
        guard !isExcluded(path) else { return false }
        return configuredRoots.contains { Self.isSameOrDescendant(path, of: $0) }
    }

    private func isWithinIndexedScope(_ path: String) -> Bool {
        guard !isExcluded(path) else { return false }
        let roots = storeRoots.isEmpty ? configuredRoots : storeRoots
        return roots.contains { Self.isSameOrDescendant(path, of: $0) }
    }

    nonisolated private static func isSameOrDescendant(_ path: String, of root: String) -> Bool {
        path == root || path.hasPrefix(root == "/" ? "/" : root + "/")
    }

    nonisolated private static func shortPaths(_ paths: [String]) -> [String] {
        paths.map(PathSpelling.short)
    }

    private static func shortPaths(_ paths: Set<String>) -> Set<String> {
        Set(paths.map(PathSpelling.short))
    }

    private func ownsSearch(in searched: IndexStore, files: IndexScopedFiles?) -> Bool {
        store === searched && !Task.isCancelled && files?.isInvalidated() != true
    }

    package func search(_ text: String, in scope: URL? = nil, limit: Int = 500) async -> (hits: [IndexHit], total: Int)? {
        guard let store else { return nil }
        var query = IndexQuery.parse(text)
        if let scope { query.scopePath = scope.lexicallyStandardized.path }
        guard !query.isEmpty else { return ([], 0) }
        let files = worker?.scopedFiles(excluding: chosen.paths)
        let result = await Self.run(query, store, limit, scopedFiles: files)
        return ownsSearch(in: store, files: files) ? result : nil
    }

    /// Like `search`, but plain English is understood too; returns how it was interpreted when it was.
    package func understand(_ text: String, in scope: URL? = nil, limit: Int = 500) async -> (hits: [IndexHit], total: Int, interpretation: SearchFilter?)? {
        guard let store else { return nil }
        let files = worker?.scopedFiles(excluding: chosen.paths)
        let result = await IndexSearch.understand(text, scopePath: scope?.lexicallyStandardized.path,
                                                  in: store, limit: limit, scopedFiles: files)
        return ownsSearch(in: store, files: files) ? result : nil
    }

    /// The index's roots inside `folder` (your home folder and Applications, when searching `/` or `/Users`): a folder
    /// search skips reading those and takes them from the index instead.
    package func indexedParts(inside folder: URL) async -> FolderSearch.IndexedParts? {
        guard let store else { return nil }
        let base = await Self.resolved(folder)
        guard self.store === store, !Task.isCancelled else { return nil }
        let files = worker?.scopedFiles(excluding: chosen.paths)
        let parts = await Self.indexedParts(inside: base, store: store, scopedFiles: files)
        return ownsSearch(in: store, files: files) ? parts : nil
    }

    @concurrent private static func indexedParts(inside base: String, store: IndexStore,
                                                 scopedFiles: IndexScopedFiles?) async -> FolderSearch.IndexedParts? {
        let prefix = base == "/" ? "/" : base + "/"
        let roots = store.read { store in Self.shortPaths(store.roots.map(\.path)) }
            .filter { $0.hasPrefix(prefix) }
            .map { FolderSearch.IndexedParts.Root(path: $0, depth: $0.dropFirst(prefix.count).split(separator: "/").count) }
        return roots.isEmpty ? nil : FolderSearch.IndexedParts(store: store, roots: roots, scopedFiles: scopedFiles)
    }

    /// Whether a search in `folder` can use the index: the folder is in it and wasn't left out (folders kept out for
    /// privacy are listed but not read). Anything else — outside your home folder and Applications, other disks,
    /// a folder too new to be indexed yet — is searched directly (`FolderSearch`).
    package func covers(_ folder: URL) async -> Bool {
        guard let store else { return false }
        let path = await Self.resolved(folder)
        func current() -> Bool { self.store === store && !Task.isCancelled && !isExcluded(path) }
        guard current(), let root = await Self.coveringRoot(path, store: store), current(),
              await Self.sameVolume(path, root) else { return false }
        return current()
    }

    @concurrent private static func coveringRoot(_ path: String, store: IndexStore) async -> String? {
        store.read { store in
            guard let id = store.lookupScope(path),
                  store.flags[Int(id)] & (IndexStore.Flag.directory | IndexStore.Flag.symlink) == IndexStore.Flag.directory
            else { return nil }
            return store.roots.first { isSameOrDescendant(path, of: PathSpelling.short($0.path)) }?.path
        }
    }

    /// Whether `folder` is inside the index's folders or contains one. Until the first index is built, searches there
    /// wait for it rather than reading your home folder (and the folders macOS guards in it) directly.
    package func overlapsIndexedFolders(_ folder: URL) async -> Bool {
        let path = await Self.resolved(folder)
        return Self.shortPaths(await Self.roots(of: folders)).contains { root in
            path == root || path.hasPrefix(root + "/") || root.hasPrefix(path == "/" ? "/" : path + "/")
        }
    }

    nonisolated private static func resolved(_ folder: URL) async -> String {
        await OwnThread.run {
            folder.resolvingSymlinksInPath().lexicallyStandardized.path
        }
    }

    nonisolated private static func sameVolume(_ a: String, _ b: String) async -> Bool {
        await OwnThread.run {
            var first = stat(), second = stat()
            return stat(a, &first) == 0 && stat(b, &second) == 0 && first.st_dev == second.st_dev
        }
    }

    /// The folders the index covers, given the home folder's real path.
    package nonisolated static func roots(home: String) -> [String] { [home, "/Applications"] }

    @concurrent package static func realHome() async -> String {
        RealPath.of(FileManager.default.homeDirectoryForCurrentUser.path)
    }

    /// The real paths of the folders it indexes, the home folder first.
    @concurrent private static func roots(of folders: (home: URL, applications: URL)?) async -> [String] {
        guard let folders else { return roots(home: await realHome()) }
        return [RealPath.of(folders.home.path), RealPath.of(folders.applications.path)]
    }

    // MARK: - The folders you exclude

    /// Automatic size walks skip excluded or unread indexed folders. With indexing off every folder is opt-in.
    package func leavesSizeUntilAsked(_ folder: URL) -> Bool {
        !isOn || isExcludedByChoice(folder) || holdsUnread(folder.lexicallyStandardized.path)
    }

    /// What a direct read of a folder leaves out while the index is off: the folders the index would leave out, so a
    /// search of your home folder opens none that macOS guards and finds what the index would. Nothing while the
    /// index is on, when only folders outside it are read directly; never the folder read itself or one that holds it.
    /// `path` is where the read starts (`FolderSearch.path(of:)`), and they are spelled the way it spells what it finds.
    package func foldersLeftOut(below path: String) async -> Set<String> {
        guard !isOn else { return [] }
        let searched = IndexExcludedFolders([path])
        let config = await currentConfig()
        // No index is running to have looked: another volume mounted in what it would cover is left out here too.
        let mounted = await Self.volumes(mountedIn: config.roots, by: mountedVolumes)
        let notRead = Self.shortPaths(config.excluded.union(mounted))
        return notRead.filter { searched.covers($0) && !searched.contains($0) }
    }

    /// Whether `folder` is one you excluded, or inside one.
    package func isExcludedByChoice(_ folder: URL) -> Bool {
        chosen.covers(folder.lexicallyStandardized.path)
    }

    /// Waits until the folders you excluded are known by their real paths too.
    package func chosenFoldersResolved() async {
        await resolvingChosen?.value
    }

    /// Adds `added` to the excluded folders, by their real paths; returns those it can't exclude, and why.
    package func exclude(_ added: [URL]) async -> [IndexExclusions.Refused] {
        let paths = await realPaths(added)
        let roots = await Self.roots(of: folders)
        // The list is read after the waits, so a folder removed from it meanwhile stays removed.
        let result = IndexExclusions.adding(paths, to: preferences.indexExcludedFolders, roots: roots)
        preferences.indexExcludedFolders = result.folders
        return result.refused
    }

    /// Takes `folder` off the excluded folders: the index reads it again.
    package func include(_ folder: String) {
        preferences.indexExcludedFolders = IndexExclusions.removing(folder, from: preferences.indexExcludedFolders)
    }

    private func exclusionsChanged() {
        worker?.invalidateGeneratedSearches()
        chosen = IndexExcludedFolders(spelledChoices())
        resolveChosen()
        // The index first takes the change as pending, then rows are told: a folder taken off the list is then the
        // index's own to size, and no view walks it beside the index's read.
        refreshConfig()
        publishChangesNow(.all)
    }

    /// Only the latest list's real paths are added; until they arrive, its folders are known as they're spelled.
    private func resolveChosen() {
        resolvingChosen?.cancel()
        resolvingChosen = nil
        let listed = preferences.indexExcludedFolders
        guard !listed.isEmpty else { return }
        let folders = folders, realPaths = realPaths
        resolvingChosen = Task { [weak self] in
            let roots = await Self.roots(of: folders)
            let real = await realPaths(listed.map { URL(filePath: $0) })
            guard !Task.isCancelled, let self else { return }
            let resolved = IndexExcludedFolders(Self.spellings(of: real, roots: roots))
            guard !resolved.isSubset(of: chosen) else { return }
            worker?.invalidateGeneratedSearches()
            for folder in resolved.paths { chosen.insert(folder) }
            publishChangesNow(.all)
        }
    }

    /// The folders you excluded that the index can leave out, as saved (real paths) and as views spell them (without
    /// `/private`); read without waiting on a disk, while the worker gets them from `currentConfig`.
    private func spelledChoices() -> [String] {
        Self.spellings(of: preferences.indexExcludedFolders, roots: spelledRoots)
    }

    /// The folders it indexes as they are spelled, without asking a disk where they really are.
    private var spelledRoots: [String] {
        folders.map { [$0.home.path, $0.applications.path] } ?? Self.roots(home: Places.home.path)
    }

    private nonisolated static func spellings(of listed: [String], roots: [String]) -> [String] {
        let excluded = IndexExclusions.leftOut(listed, roots: roots + roots.map(PathSpelling.short))
        return excluded + excluded.map(PathSpelling.short)
    }

    package func recentFiles(days: Int = 7, limit: Int = 400) async -> [IndexHit]? {
        guard let store else { return nil }
        let clampedDays = max(-365_000, min(365_000, days))
        let raw = max(0, Date().timeIntervalSince1970 - Double(clampedDays) * 86_400)
        let since = raw.isFinite ? UInt32(clamping: Int64(min(raw, Double(UInt32.max)))) : 0
        return await Self.recent(store, since, limit)
    }

    /// Duplicate files of at least `minSize`, largest savings first. `progress` reports (done, total) size groups.
    package func duplicates(minSize: Int64 = 1_000_000, progress: @escaping @Sendable (Int, Int) -> Void,
                    isCancelled: @escaping @Sendable () -> Bool) async -> [DuplicateGroup]? {
        guard let store else { return nil }
        return await Self.findDuplicates(store, minSize, progress, isCancelled)
    }

    @concurrent
    private nonisolated static func findDuplicates(_ store: IndexStore, _ minSize: Int64, _ progress: @escaping @Sendable (Int, Int) -> Void,
                                                   _ isCancelled: @escaping @Sendable () -> Bool) async -> [DuplicateGroup] {
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        return await withTaskCancellationHandler {
            await OwnThread.run {
                let stopped: @Sendable () -> Bool = { cancelled.withLock { $0 } || isCancelled() }
                let candidates = DuplicateFinder.candidates(in: store, minSize: minSize, isCancelled: stopped)
                return DuplicateFinder.find(candidates, progress: progress, isCancelled: stopped)
            }
        } onCancel: { cancelled.withLock { $0 = true } }
    }

    @concurrent
    private nonisolated static func run(_ query: IndexQuery, _ store: IndexStore, _ limit: Int,
                                        scopedFiles: IndexScopedFiles?) async -> (hits: [IndexHit], total: Int) {
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        return await withTaskCancellationHandler {
            IndexSearch.run(query, in: store, limit: limit, scopedFiles: scopedFiles, isCancelled: { cancelled.withLock { $0 } })
        } onCancel: { cancelled.withLock { $0 = true } }
    }

    @concurrent
    private nonisolated static func recent(_ store: IndexStore, _ since: UInt32, _ limit: Int) async -> [IndexHit] {
        IndexSearch.recent(in: store, since: since, limit: limit)
    }

    // MARK: - Configuration

    private static let guardedRelatives = [
        "Desktop", "Documents", "Downloads", "Library/Containers", "Library/Group Containers",
        "Library/Mobile Documents", "Pictures/Photos Library.photoslibrary", ".Trash",
    ]

    /// What the worker leaves out, in the spellings views use: the folders its configuration names, and the volumes
    /// it found mounted inside what it covers.
    private var excluded = IndexExcludedFolders()
    private var leftOut: (byConfiguration: Set<String>, asMountedVolumes: Set<String>) = ([], []) {
        didSet { excluded = IndexExcludedFolders(leftOut.byConfiguration.union(leftOut.asMountedVolumes)) }
    }

    /// Seeds the indexed roots and exclusions on the main actor before the off-main `RealPath` pass completes,
    /// so opening a window at launch or right after `Privacy.markAccessible` sees the updated scope immediately.
    private func syncPendingScope() {
        let roots = Self.shortPaths(spelledRoots)
        let home = roots[0]
        if configuredRoots.isEmpty {
            configuredRoots = roots
        }
        var seeded: Set<String> = [
            storage.directory.lexicallyStandardized.path,
            storage.caches.lexicallyStandardized.path,
            copies.containerCopies.root.lexicallyStandardized.path,
            copies.remoteCopies.root.lexicallyStandardized.path,
            copies.clipboardRoot.lexicallyStandardized.path,
        ]
        if let legacy = storage.legacyDirectory { seeded.insert(legacy.lexicallyStandardized.path) }
        if !Privacy.hasFullDiskAccess {
            for relative in Self.guardedRelatives {
                let path = home + "/" + relative
                if !Privacy.isKnownAccessible(path) { seeded.insert(path) }
            }
        }
        leftOut.byConfiguration = seeded
    }

    /// What the worker indexes now: the paths are read away from the main thread, which folders you've let Strata
    /// read is the app's own record.
    package func currentConfig() async -> IndexConfig {
        let roots = await Self.roots(of: folders)
        let home = roots[0]
        var guarded: Set<String> = []
        if !Privacy.hasFullDiskAccess {
            // Reading these without Full Disk Access pops a consent prompt (or reads other apps' data);
            // folders you've opened in Strata are already allowed.
            for relative in Self.guardedRelatives {
                let path = home + "/" + relative
                if !Privacy.isKnownAccessible(path) { guarded.insert(path) }
            }
        }
        // Real paths: the scanner, file events and the saved index compare those, so a link or a /var spelling would
        // otherwise bring a folder back. Settings saves them real already, which is what a volume that stopped
        // answering leaves them as.
        let listed = await realPaths(preferences.indexExcludedFolders.map { URL(filePath: $0) })
        return await Self.config(home: home, roots: roots, excluding: guarded.union(IndexExclusions.leftOut(listed, roots: roots)),
                                 storage: storage, copies: copies)
    }

    @concurrent private static func volumes(mountedIn roots: [String],
                                            by mountedVolumes: IndexMountedVolumes.Reader) async -> Set<String> {
        mountedVolumes(roots)
    }

    @concurrent private static func config(home: String, roots: [String], excluding chosenOrGuarded: Set<String>,
                                           storage: SecureStorage.Context, copies: CopyProviders) async -> IndexConfig {
        var excluded = chosenOrGuarded
        // Saving the index must not index that save and trigger another full rewrite of the index.
        excluded.insert(RealPath.of(storage.directory.path))
        // Editors may still have old drafts open. A link in place of that directory owns none of its target.
        if let legacy = storage.legacyDirectory { excluded.insert(PathSpelling.system(legacy.path)) }
        excluded.insert(RealPath.of(storage.caches.path))
        // Containers' files aren't this Mac's: their not-yet-fetched placeholders would count as their full size.
        excluded.insert(RealPath.of(copies.containerCopies.root.path))
        // Servers' copies neither: their files are another machine's, and gone when Strata quits.
        excluded.insert(RealPath.of(copies.remoteCopies.root.path))
        excluded.insert(RealPath.of(copies.clipboardRoot.path))
        // The encrypted index replaces the plain index.bin of earlier builds, and its formats one another.
        IndexPersistence.removeSuperseded(in: storage, preservingImport: true)
        return IndexConfig(roots: roots, excluded: excluded, noise: [home + "/Library"],
                           file: storage.url(IndexPersistence.cacheName), storage: storage)
    }


}

extension FileEntry {
    @concurrent package static func entries(from hits: [IndexHit]) async -> [FileEntry] {
        guard !Task.isCancelled else { return [] }
        return hits.map(FileEntry.init(hit:))
    }

    /// An entry built from an index hit, without touching the disk.
    nonisolated package init(hit: IndexHit) {
        let url = URL(fileURLWithPath: hit.path, isDirectory: hit.isDirectory)
        let type = hit.isDirectory && !hit.isPackage ? UTType.folder : UTType(filenameExtension: url.pathExtension)
        self.init(url: url, name: url.lastPathComponent, isDirectory: hit.isDirectory, isPackage: hit.isPackage,
                  isHidden: url.lastPathComponent.hasPrefix("."), isSymlink: false, isVolume: false,
                  size: hit.isDirectory ? nil : hit.size,
                  modified: Date(timeIntervalSince1970: TimeInterval(hit.mtime)), created: nil, added: nil,
                  kind: hit.isDirectory && !hit.isPackage ? String(localized: "Folder", comment: "Kind of item: a folder")
                      : FileEntry.kind(extension: url.pathExtension, isDirectory: hit.isDirectory, isPackage: hit.isPackage,
                                       size: hit.size, system: type?.localizedDescription, type: type),
                  contentType: type, isListed: false, allocatedSize: hit.allocatedSize)
    }
}

extension FileIndex {
    /// Whether `scopePath` is inside a hidden or noise subtree in the index (or the index is busy/not ready yet).
    package func includesHiddenOrNoise(_ scopePath: String) -> Bool {
        guard let store else { return true }
        return store.tryRead { store in
            guard let id = store.lookupScope(scopePath) else { return true }
            return store.isHiddenOrNoise(id) || store.isOpaquePackage(id)
        } ?? true
    }
}
