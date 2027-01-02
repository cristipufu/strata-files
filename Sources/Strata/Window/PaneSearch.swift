import AppKit

/// The searches running in one pane: a query (answered by the index, by Spotlight for tags, or by reading a folder
/// the index doesn't cover), Recents and duplicates. Only the latest runs on: one answering after another started, or
/// after the pane went elsewhere, is dropped.
@MainActor final class PaneSearch {
    private let services: BrowserServices
    private weak var pane: Pane?
    /// A tab may finish its search while another tab is on show.
    private var answer: (revision: Int, text: String)?
    var summary: String {
        guard let answer, answer.revision == pane?.navigationRevision else { return "" }
        return answer.text
    }
    var onSummary: ((String) -> Void)?
    /// The latest search's number: one answering with an older number is dropped.
    private(set) var latest = 0
    /// The search running in this pane, stopped when another starts or the pane goes elsewhere.
    private(set) var task: Task<Void, Never>?
    private var displayedQuery: Destination?
    private var changeFilter: (text: String, query: NaturalQuery?)?
    private var duplicateSearch: CancelFlag?
    /// The scan behind a search in a folder the index doesn't cover, kept while you keep searching that folder.
    private var folderScan: FolderSearch?
    /// The scope `folderScan` was made for, as asked.
    private var folderScanScope: URL?
    private let scans: DispatchQueue
    private let waitForRefresh: () async -> Void
    private let waitForScanProgress: (Duration) async -> Void
    private static let largeScanEntryCount = 200_000
    private static let scanRefreshInterval: Duration = .milliseconds(400)
    private static let largeScanRefreshInterval: Duration = .seconds(1)
    private var refreshPending = false
    private var refreshTask: Task<Void, Never>?

    init(pane: Pane, services: BrowserServices, scans: DispatchQueue = FolderSearch.scanQueue,
         waitForRefresh: @escaping () async -> Void = { try? await Task.sleep(for: .seconds(2)) },
         waitForScanProgress: @escaping (Duration) async -> Void = { try? await Task.sleep(for: $0) }) {
        self.pane = pane
        self.services = services
        self.scans = scans
        self.waitForRefresh = waitForRefresh
        self.waitForScanProgress = waitForScanProgress
    }

    isolated deinit { stop() }

    /// An index update must not keep restarting a search before its results land. Coalesce changes and leave a
    /// pause after the current read, so a busy index doesn't keep a full search running continuously.
    func refresh() {
        guard let pane else { return }
        switch pane.destination {
        case .search, .recents: break
        case .folder, .duplicates: return
        }
        refreshPending = true
        if task == nil { scheduleRefresh() }
    }

    /// The index was turned on or off: what this pane shows belongs to the other side of the switch. A folder read
    /// before left out other folders, or took part of its answer from an index that is gone, so it is let go, still
    /// reading or not; then the search starts over at once.
    func indexSwitched() {
        discardScan()
        run()
    }

    /// An external tool can change entries outside the index. A cached directory scan cannot answer that refresh.
    func refreshAfterFileChanges() {
        guard let pane, pane.browser.isShowingResults else { return }
        switch pane.destination {
        case .folder: return
        case .search, .recents:
            discardScan()
            runSearch()
        case .duplicates: findDuplicates(keepingResults: true)
        }
    }

    private func discardScan() {
        folderScan?.cancel()
        folderScan = nil
        folderScanScope = nil
    }

    private func cancelRefresh() {
        refreshTask?.cancel()
        refreshTask = nil
        refreshPending = false
    }

    private func scheduleRefresh() {
        guard refreshTask == nil, let target = pane?.destination else { return }
        let generation = latest, wait = waitForRefresh
        refreshTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            await wait()
            guard !Task.isCancelled, let self, latest == generation, let pane, pane.destination == target else { return }
            refreshTask = nil
            // Hidden meanwhile: the tab catches up when it is shown, not now.
            guard pane.browser.isOnShow() else {
                refreshPending = false
                return pane.missIndexChanges(.all)
            }
            runSearch()
        }
    }

    private func finished(_ generation: Int) {
        guard generation == latest else { return }
        task = nil
        if refreshPending { scheduleRefresh() }
    }

    /// Runs what the pane shows: its query or Recents, or a search for duplicates.
    func run() {
        guard let p = pane else { return }
        switch p.destination {
        case .search, .recents: runSearch()
        case .duplicates: findDuplicates()
        case .folder: break
        }
    }

    /// The pane goes to `target`: what doesn't serve it stops. A finished folder scan stays a minute, so Back shows its
    /// results at once; a search left behind stops (a Spotlight query would otherwise run on to its time limit).
    func leave(for target: Destination) {
        cancelRefresh()
        displayedQuery = nil
        changeFilter = nil
        if target != .duplicates { duplicateSearch?.set() }
        if case .search = target {} else {
            task?.cancel()
            task = nil
        }
        if case .search(_, let scope?) = target, scope == folderScanScope {} else if folderScan?.isFinished == false {
            discardScan()
        }
    }

    /// The pane is closing.
    func stop() {
        cancelRefresh()
        task?.cancel()
        task = nil
        duplicateSearch?.set()
        duplicateSearch = nil
        discardScan()
    }

    private func runSearch() {
        guard let pane else { return }
        cancelRefresh()
        latest += 1
        task?.cancel()
        let request = SearchRequest(owner: self, pane: pane)
        task = Task { await request.run() }
    }

    /// Reading a saved content index can outlive a tab. Hold the services for the
    /// request, and resolve its original pane only when it is time to show rows.
    private struct SearchRequest {
        private weak var owner: PaneSearch?
        private let services: BrowserServices
        private let target: Destination
        private let generation: Int
        private let revision: Int

        init(owner: PaneSearch, pane: Pane) {
            self.owner = owner
            services = owner.services
            target = pane.destination
            revision = pane.navigationRevision
            generation = owner.latest
        }

        private var currentPane: Pane? {
            guard let owner, let pane = owner.pane, pane.navigationRevision == revision,
                  owner.isCurrent(generation, pane, target) else { return nil }
            return pane
        }

        func run() async {
            defer { owner?.finished(generation) }
            guard currentPane != nil else { return }
            switch target {
            case .search(let text, let scope):
                await runQuery(text, in: scope)
            case .recents:
                await runRecents()
            case .folder, .duplicates:
                break
            }
        }

        private func runQuery(_ text: String, in scope: URL?) async {
            if let query = SpotlightQuery.parse(text) {
                await searchSpotlight(query, in: scope)
            } else if let scope, await !services.index.covers(scope) {
                guard currentPane != nil else { return }
                let overlaps = await services.index.overlapsIndexedFolders(scope)
                guard canSearchDirectly(in: scope, overlaps: overlaps) else { return }
                await searchDirectly(text, in: scope)
            } else {
                await searchIndex(text, in: scope)
            }
        }

        private func searchIndex(_ text: String, in scope: URL?) async {
            guard currentPane != nil else { return }
            owner?.discardScan()
            let givenUpBefore = NameRegex.namesGivenUp
            let understood = await services.index.understand(text, in: scope)
            guard currentPane != nil else { return }
            guard let result = understood else {
                if let pane = currentPane { owner?.showIndexing(pane) }
                return
            }
            let byName = await FileEntry.entries(from: result.hits)
            guard currentPane != nil else { return }
            let query = contentQuery(text, interpretation: result.interpretation, in: scope)
            let showedNames = query != nil && showNames(byName, total: result.total)
            guard currentPane != nil else { return }
            let byContent = await contentMatches(query, interpretation: result.interpretation, besides: byName, in: scope)
            guard let pane = currentPane, let owner else { return }
            let total = result.total + byContent.count
            if !showedNames || !byContent.isEmpty {
                pane.browser.showResults(byName + byContent, total: total)
                guard currentPane != nil else { return }
            }
            owner.displayedQuery = target
            let scopeName = scope.map { Places.displayName($0, copies: services.copies, names: services.folderNames) }
            owner.show(summary: PaneSearch.resultsSummary(total: total, in: scopeName, byContent: byContent.count,
                                                          interpretation: result.interpretation, patternGaveUp: NameRegex.namesGivenUp > givenUpBefore))
        }

        /// A refresh keeps selected content matches visible while the next results load.
        private func showNames(_ names: [FileEntry], total: Int) -> Bool {
            guard !names.isEmpty, let pane = currentPane, let owner, owner.displayedQuery != target,
                  pane.browser.pending.selection == nil else { return false }
            pane.browser.showResults(names, total: total)
            if currentPane != nil { owner.show(summary: String(localized: "Searching…")) }
            return true
        }

        private func contentQuery(_ text: String, interpretation: SearchFilter?, in scope: URL?) -> String? {
            guard services.contentIndex.scope.searches(in: scope) else { return nil }
            let plainNames = interpretation == nil && IndexQuery.parse(text).searchesContent
            let query = interpretation?.contentQuery ?? (plainNames ? text : nil)
            return query.flatMap { $0.count >= 3 ? $0 : nil }
        }

        /// An interpreted query's kinds, sizes and dates apply to content matches too.
        private func contentMatches(_ query: String?, interpretation: SearchFilter?, besides byName: [FileEntry],
                                    in scope: URL?) async -> [FileEntry] {
            guard let query else { return [] }
            let hits = await services.contentIndex.search(query, in: scope, limit: 15)
            guard currentPane != nil, !hits.isEmpty else { return [] }
            return await Self.additionalEntries(hits.map(\.url), besides: byName, satisfying: interpretation)
        }

        @concurrent
        private static func additionalEntries(_ urls: [URL], besides byName: [FileEntry],
                                              satisfying interpretation: SearchFilter?) async -> [FileEntry] {
            var structural = interpretation
            structural?.nameContains = []
            structural?.keywords = []
            let known = Set(byName.map { $0.url.lexicallyStandardized.path })
            let additional = urls.filter { !known.contains($0.lexicallyStandardized.path) }
            return await PaneSearch.entries(additional).filter { entry in structural.map { $0.matches(entry) } ?? true }
        }

        private func runRecents() async {
            let recent = await services.index.recentFiles()
            guard currentPane != nil else { return }
            guard recent != nil || services.index.isOn else {
                if let pane = currentPane { owner?.showIndexOff(pane) }
                return
            }
            let hits = recent ?? []
            let entries = await FileEntry.entries(from: hits)
            currentPane?.browser.showResults(entries, total: hits.count)
        }

        private func searchSpotlight(_ query: SpotlightQuery, in scope: URL?) async {
            owner?.discardScan()
            guard !query.unsupportedSourceFilters else {
                currentPane?.browser.showMessage(symbol: "line.3.horizontal.decrease", title: String(localized: "Filters…"),
                                                 message: String(localized: "Check the size and date filters. Download origin cannot be combined with name patterns, exclusions or folder filters."))
                show(summary: "")
                return
            }
            let result = await SpotlightSearch.run(query.predicate, scope: scope)
            guard currentPane != nil else { return }
            let entries = await PaneSearch.entries(result.urls)
            currentPane?.browser.showResults(entries, total: result.total)
            guard currentPane != nil else { return }
            var parts: [String]
            if let scope {
                let name = Places.displayName(scope, copies: services.copies, names: services.folderNames)
                parts = [result.total == 0 ? String(localized: "No results in “\(name)”")
                    : String(localized: "\(result.total) results in “\(name)”", comment: "plural")]
            } else {
                parts = [result.total == 0 ? String(localized: "No results on this Mac")
                    : String(localized: "\(result.total) results on this Mac", comment: "plural")]
            }
            parts.append(query.summary)
            if result.total > result.urls.count {
                parts.append(String(localized: "first \(result.urls.count) shown", comment: "plural"))
            }
            if result.timedOut { parts.append(String(localized: "Spotlight took too long; results may be incomplete")) }
            show(summary: parts.joined(separator: " · "))
        }

        /// A folder the index doesn't cover is read directly, unless that would duplicate the first index while it's
        /// built (and ask for the folders macOS guards in it), or macOS would ask before Strata reads it.
        private func canSearchDirectly(in scope: URL, overlaps: Bool) -> Bool {
            guard let pane = currentPane else { return false }
            // With indexing off we can read the folder immediately.
            if services.index.isOn, !services.index.isReady, overlaps {
                owner?.showIndexing(pane)
                return false
            }
            if Privacy.measuringWouldPrompt(scope, browsing: pane.location) {
                // A saved search or link must not trigger a macOS permission prompt.
                let name = Places.displayName(scope, copies: services.copies, names: services.folderNames)
                pane.browser.showMessage(symbol: "lock", title: String(localized: "Open “\(name)” to search it"),
                                         message: String(localized: "macOS asks before apps read this folder. Open it in Strata Files once, then search it."))
                show(summary: "")
                return false
            }
            return true
        }

        private func scan(for scope: URL) async -> FolderSearch? {
            let path = await FolderSearch.path(of: scope)
            guard currentPane != nil else { return nil }
            if let current = owner?.folderScan, current.canServe(path) { return current }
            let indexed = await services.index.indexedParts(inside: scope)
            guard currentPane != nil else { return nil }
            let leftOut = await services.index.foldersLeftOut(below: path)
            guard currentPane != nil, let owner else { return nil }
            owner.discardScan()
            let search = FolderSearch(path: path, indexed: indexed, leavingOut: leftOut, queue: owner.scans)
            owner.folderScan = search
            owner.folderScanScope = scope
            search.start()
            return search
        }

        /// Typing in the same folder reuses the scan while matches arrive.
        private func searchDirectly(_ text: String, in scope: URL) async {
            guard let search = await scan(for: scope), let waitForScanProgress = owner?.waitForScanProgress else { return }
            let name = Places.displayName(scope, copies: services.copies, names: services.folderNames)
            // Avoid flashing “Searching…” when the folder is small.
            if !search.isFinished { try? await Task.sleep(for: .milliseconds(120)) }
            guard currentPane != nil else { return }
            let query = FolderSearch.Query(text, in: search)
            var shown = -1
            var lastScannedCount: Int?
            while currentPane != nil {
                if let count = lastScannedCount {
                    // Searching takes the store's read lock, so large scans get more time between queries.
                    let large = count > PaneSearch.largeScanEntryCount
                    await waitForScanProgress(large ? PaneSearch.largeScanRefreshInterval : PaneSearch.scanRefreshInterval)
                    guard currentPane != nil else { return }
                }
                let finished = search.isFinished
                let scanned = search.scannedCount
                // A stalled reader adds no searchable data. Completion still needs a final query, even for an empty folder.
                guard finished || lastScannedCount != scanned else { continue }
                lastScannedCount = scanned
                let found = await query.results()
                guard currentPane != nil else { return }
                if finished || found.total > 0, finished || found.total != shown {
                    shown = found.total
                    let entries = await FileEntry.entries(from: found.hits)
                    currentPane?.browser.showResults(entries, total: found.total)
                } else if shown < 0 {
                    shown = 0
                    currentPane?.browser.showMessage(symbol: "magnifyingglass", title: String(localized: "Searching…"),
                                                     message: String(localized: "“\(name)” isn’t in the index, so Strata Files is reading it directly."))
                }
                guard currentPane != nil else { return }
                if finished {
                    var parts = [found.total == 0 ? String(localized: "No results in “\(name)”")
                        : String(localized: "\(found.total) results in “\(name)”", comment: "plural")]
                    if let filter = found.interpretation { parts.append(filter.summary) }
                    parts.append(search.usesIndex ? String(localized: "searched directly, indexed folders from the index")
                                                  : String(localized: "not indexed, searched directly"))
                    show(summary: parts.joined(separator: " · "))
                    if currentPane != nil { owner?.expire(search) }
                    return
                }
                show(summary: String(localized: "Searching “\(name)” directly… \(scanned) items", comment: "plural"))
            }
        }

        private func show(summary: String) {
            guard currentPane != nil else { return }
            owner?.show(summary: summary)
        }
    }

    /// Whether `generation` is still the pane's latest search, and the pane still shows it.
    private func isCurrent(_ generation: Int, _ p: Pane, _ target: Destination) -> Bool {
        !Task.isCancelled && generation == latest && p.search === self && p.destination == target
    }

    private func showIndexing(_ p: Pane) {
        guard services.index.isOn else { return showIndexOff(p) }
        p.browser.showMessage(symbol: "hourglass", title: String(localized: "Indexing…"),
                              message: String(localized: "Search works as soon as the first index is built."))
        show(summary: "")
    }

    /// What needs the index says so while it is turned off, with the way to the switch.
    private func showIndexOff(_ p: Pane) {
        let showSetting = services.showSetting
        p.browser.showMessage(
            symbol: "magnifyingglass", title: String(localized: "The index is turned off"),
            message: String(localized: "Search across your Mac, Recents and Duplicates need it. To search a folder, open it and search there: Strata Files reads it directly."),
            button: (String(localized: "Open Index Settings…"), { showSetting(.indexFiles) }))
        show(summary: "")
    }

    /// "12 results in “Documents” · 2 by content · PDFs": how many, where, how many by content, and the search as
    /// it was understood.
    static func resultsSummary(total: Int, in scopeName: String?, byContent: Int, interpretation: SearchFilter?,
                               patternGaveUp: Bool) -> String {
        var parts: [String]
        if let name = scopeName {
            parts = [total == 0 ? String(localized: "No results in “\(name)”")
                : String(localized: "\(total) results in “\(name)”", comment: "plural")]
        } else {
            parts = [total == 0 ? String(localized: "No results everywhere")
                : String(localized: "\(total) results everywhere", comment: "plural")]
        }
        if byContent > 0 {
            parts.append(String(localized: "\(byContent) by content", comment: "plural"))
        }
        if let filter = interpretation { parts.append(filter.summary) }
        if patternGaveUp {
            parts.append(String(localized: "the pattern took too long on some names, so they’re left out"))
        }
        return parts.joined(separator: " · ")
    }

    private func show(summary: String) {
        guard !Task.isCancelled, let pane else { return }
        answer = (pane.navigationRevision, summary)
        onSummary?(summary)
    }

    @concurrent
    private static func entries(_ urls: [URL]) async -> [FileEntry] {
        var found: [FileEntry] = []
        for url in urls {
            guard !Task.isCancelled else { return [] }
            if let entry = autoreleasepool(invoking: { FileEntry(url: url) }) { found.append(entry) }
        }
        return found
    }

    @concurrent
    private static func duplicateEntries(_ groups: [DuplicateGroup]) async -> [String: FileEntry] {
        var found: [String: FileEntry] = [:]
        for group in groups {
            for path in group.paths {
                guard !Task.isCancelled else { return [:] }
                if let entry = autoreleasepool(invoking: { FileEntry(url: URL(fileURLWithPath: path)) }) { found[path] = entry }
            }
        }
        return found
    }

    private func expire(_ search: FolderSearch) {
        Task { [weak self, weak search] in
            try? await Task.sleep(for: .seconds(61))
            if let self, let search, folderScan === search { discardScan() }
        }
    }

    /// Hashes candidates in the background; leaving the view cancels it.
    private func findDuplicates(keepingResults: Bool = false) {
        guard let p = pane else { return }
        latest += 1
        let generation = latest
        task?.cancel()
        task = nil
        duplicateSearch?.set()
        guard services.index.isOn else { return showIndexOff(p) }
        guard services.index.isReady else {
            p.browser.showMessage(symbol: "hourglass", title: String(localized: "Indexing…"),
                                  message: String(localized: "Duplicates appear once the first index is built."))
            return
        }
        if !keepingResults {
            p.browser.showMessage(symbol: "square.on.square", title: String(localized: "Looking for duplicates…"))
        }
        let cancelled = CancelFlag()
        duplicateSearch = cancelled
        let services = services
        let updates = LatestUpdate<(Int, Int)> { [weak self, weak p] update in
            guard !keepingResults, !cancelled.isSet else { return }
            self?.showDuplicateProgress(update.0, update.1, in: p, generation: generation)
        }
        task = Task { [weak self, weak p] in
            defer { updates.cancel(); self?.finished(generation) }
            let groups = await services.index.duplicates(progress: { done, total in
                updates.send((done, total))
            }, isCancelled: { cancelled.isSet }) ?? []
            guard !Task.isCancelled, !cancelled.isSet else { return }
            let shown = Array(groups.prefix(500))
            // Each copy's details are read away from the main thread: up to 500 groups of them.
            let byPath = await Self.duplicateEntries(shown)
            guard let self, let p, isCurrent(generation, p, .duplicates), !cancelled.isSet else { return }
            let reclaimable = groups.map(\.reclaimable).saturatingSum
            let rows = shown.map { group in
                let entries = group.paths.compactMap { byPath[$0] }
                let name = (group.paths.first as NSString?)?.lastPathComponent ?? ""
                let detail = [
                    String(localized: "\(group.paths.count) copies", comment: "plural"),
                    String(localized: "\(Format.bytes(group.size)) each", comment: "Size of each copy of a duplicate file"),
                    String(localized: "\(Format.bytes(group.reclaimable)) to reclaim", comment: "Disk space freed by removing the extra copies"),
                ].joined(separator: " · ")
                return ResultGroup(title: name, detail: detail, entries: entries)
            }.filter { $0.entries.count > 1 }
            if rows.isEmpty {
                p.browser.showMessage(symbol: "checkmark.circle", title: String(localized: "No duplicates"),
                                      message: String(localized: "No identical files of 1 MB or more."))
            } else {
                p.browser.showGroups(rows, summary: String(localized: "\(groups.count) sets of duplicates", comment: "plural") + " · "
                                     + String(localized: "\(Format.bytes(reclaimable)) to reclaim", comment: "Disk space freed by removing the extra copies"))
            }
        }
    }

    private func showDuplicateProgress(_ done: Int, _ total: Int, in pane: Pane?, generation: Int) {
        guard let pane, isCurrent(generation, pane, .duplicates), task?.isCancelled == false, total > 0 else { return }
        pane.browser.emptyState.show(symbol: "square.on.square", title: String(localized: "Looking for duplicates…"),
                                     message: String(localized: "Checked \(done.formatted()) of \(total) size groups.", comment: "plural"))
    }

    /// Whether `changes` can alter what this pane's active search or Recents view shows.
    func affects(_ changes: IndexChanges) -> Bool {
        guard let pane else { return false }
        switch pane.destination {
        case .folder, .duplicates:
            return false
        case .recents:
            return changes.affectsRecents
        case .search(let text, let scope):
            // The same query can receive hundreds of notifications during a build.
            if changeFilter?.text != text {
                changeFilter = (text, SpotlightQuery.parse(text) == nil ? NaturalQuery(text) : nil)
            }
            guard let query = changeFilter?.query else {
                return scope.map { changes.affects($0.path) } ?? true
            }
            let scopePath = scope?.lexicallyStandardized.path ?? query.syntax.scopePath
            if query.filtersBySize && changes.affectsFolderSizes(in: scopePath) { return true }
            let includeHiddenAndNoise = query.syntax.includeHidden || query.syntax.includeNoise
                || (scopePath.map { services.index.includesHiddenOrNoise($0) } ?? false)
            if let scopePath {
                return changes.affects(scopePath, includeHiddenAndNoise: includeHiddenAndNoise)
            }
            return includeHiddenAndNoise ? changes.hasChanges : changes.affectsSearch
        }
    }
}
