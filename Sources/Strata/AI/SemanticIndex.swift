import Foundation
import StrataIndex
import UniformTypeIdentifiers
import os

/// One document that matches a content search.
package nonisolated struct SemanticHit: Sendable, Hashable, Identifiable {
    package var id: URL { url }
    package let url: URL
    /// From the document's metadata or first heading, when it has one.
    package let title: String?
    /// 0…1, blended from meaning (embeddings) and wording (keywords).
    package let score: Float
    /// The best-matching passage, about one or two sentences, for display.
    package let snippet: String
    /// Words in `snippet` that match the query, for bolding.
    package let highlights: [String]
    /// 1-based page of the snippet, for PDFs.
    package let page: Int?
    package let semanticScore: Float
    package let keywordScore: Float
}

package nonisolated struct SemanticIndexProgress: Sendable {
    package enum Phase: String, Sendable { case scanning, indexing, saving, done }
    package var phase: Phase
    package var processed = 0
    package var total = 0
    /// Documents in the index so far.
    package var indexedFiles = 0
    package var current: URL?
    package var fraction: Double { total == 0 ? (phase == .done ? 1 : 0) : Double(processed) / Double(total) }
}

/// On-device semantic search over the text of documents in a few root folders (Documents, Desktop, Downloads…).
///
/// Indexing extracts text (`TextExtractor`), splits it into overlapping ~1,000-character passages and stores, per passage,
/// Float16 embeddings plus keyword statistics under `~/Library/Application Support/dev.strata.app/semantic/`. Passes are incremental
/// (path, size, modification date), notice deletions, run at utility priority with a pause between files, and stop when their
/// task is cancelled.
///
/// Search blends three on-device signals, because each alone misses things (measured on the harness corpus):
/// - the mean of `NLEmbedding.wordEmbedding` vectors of a passage's distinct words: the best topical signal ("dessert" → cake);
/// - optionally `NLEmbedding.sentenceEmbedding`: slower, adds little on top (off by default);
/// - BM25 keyword scoring: exact names, numbers and rare words that embeddings blur.
package actor SemanticIndex {
    package nonisolated struct Configuration: Sendable {
        package var roots: [URL]
        /// Whose key seals it.
        package let storage: SecureStorage.Context
        /// Made when the index is first saved, not before.
        package var storeDirectory: URL
        package var extraction = TextExtractor.Options(maxCharacters: 40_000, maxPDFPages: 20)
        package var chunkSize = 1000
        package var chunkOverlap = 160
        package var maxChunksPerFile = 24
        /// Also embed passages with the sentence model (~0.1 ms per character; about 20× slower indexing).
        package var sentenceEmbeddings = false
        /// Pause between files; longer in Low Power Mode or when the Mac is hot.
        package var throttle: Duration = .milliseconds(15)
        package var maxFiles = 40_000
        /// Skip folders that are git work trees.
        package var skipsRepositories = true
        package var excludedFolderNames = Set(IndexFolderKind.generatedFolderNames).union([
            ".git", "build", "Carthage", "vendor", "target", "dist", "Library",
        ])
        /// Results below this blended score are dropped.
        package var minimumScore: Float = 0.2
        /// Whether a file is a dataless cloud placeholder (`SF_DATALESS`) that must not be materialized by indexing.
        package var isDataless: @Sendable (URL) -> Bool = { DatalessFile.isDataless($0.path) }

        package init(roots: [URL], storage: SecureStorage.Context) {
            self.roots = roots
            self.storage = storage
            storeDirectory = storage.directory.appending(path: "semantic", directoryHint: .isDirectory)
        }
    }

    package nonisolated let scope: ContentIndexScope

    package nonisolated static var standardRoots: [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return ["Documents", "Desktop", "Downloads"].map { home.appending(path: $0, directoryHint: .isDirectory) }
    }

    package private(set) var configuration: Configuration
    private let indexEmbedder: Embedder
    private let queryEmbedder: Embedder

    private struct Write {
        let checkpoint: SemanticCheckpoint
        let task: Task<ContentIndexDatabase.Revision, Error>
    }

    private nonisolated final class Pass {
        let policy: ContentIndexScope.Snapshot
        var refreshed: Set<String>

        init(policy: ContentIndexScope.Snapshot, refreshed: Set<String>) {
            self.policy = policy
            self.refreshed = refreshed
        }
    }

    private nonisolated final class Load {
        enum Outcome { case ready, retryAll, failed }
        let id: UUID
        let detail: SemanticDetail
        let task: Task<Void, Never>
        var readers: [UUID: CheckedContinuation<Outcome, Never>] = [:]
        var revisions: [ContentIndexDatabase.Revision] = []

        init(id: UUID, detail: SemanticDetail, task: Task<Void, Never>) {
            self.id = id
            self.detail = detail
            self.task = task
        }

        func finish(_ outcome: Outcome) {
            let waiting = readers.values
            readers.removeAll()
            for reader in waiting { reader.resume(returning: outcome) }
        }
    }

    private enum State {
        case unloaded
        case ready
        case unavailable
        case failedReset
        case resetting(Task<Void, Error>)
    }

    private let storage: any SemanticStorage
    private var library: SemanticLibrary
    private var state: State = .unloaded
    private var reading: Load?
    private var writing: Write?
    private var activeSearches = 0
    private var releaseWhenIdle = false
    private var idleRelease: Task<Void, Never>?
    private let waitForIdle: @Sendable () async -> Void
    private var generation = UUID()
    private var pass: Pass?
    private var refreshes: [String: UUID] = [:]
    private static let checkpointInterval: Duration = .seconds(30)
    static let waitForSearchIdle: @Sendable () async -> Void = { try? await Task.sleep(for: .seconds(60)) }
    private let log = Logger(subsystem: "dev.strata.app", category: "content-index")
    private let now: @Sendable () -> ContinuousClock.Instant
    private var lastSave: ContinuousClock.Instant

    package init(configuration: Configuration, indexEmbedder: Embedder? = nil, queryEmbedder: Embedder? = nil,
                 now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        self.init(configuration: configuration, storage: SemanticDocumentStore(configuration: configuration),
                  indexEmbedder: indexEmbedder, queryEmbedder: queryEmbedder, now: now)
    }

    init(configuration: Configuration, storage: any SemanticStorage, indexEmbedder: Embedder? = nil,
         queryEmbedder: Embedder? = nil, now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
         waitForIdle: @escaping @Sendable () async -> Void = SemanticIndex.waitForSearchIdle) {
        scope = ContentIndexScope(roots: configuration.roots)
        self.configuration = configuration
        self.storage = storage
        self.waitForIdle = waitForIdle
        self.now = now
        lastSave = now()
        library = SemanticLibrary(sentences: configuration.sentenceEmbeddings)
        self.indexEmbedder = indexEmbedder ?? Embedder(label: "dev.strata.semantic.index", qos: .utility, sentences: configuration.sentenceEmbeddings)
        self.queryEmbedder = queryEmbedder ?? Embedder(label: "dev.strata.semantic.query", qos: .userInitiated, sentences: configuration.sentenceEmbeddings)
    }

    deinit { idleRelease?.cancel() }

    package var indexedFileCount: Int { library.indexedFileCount }
    package var vectorStorageBytes: (word: Int, sentence: Int) { library.corpus.vectorStorageBytes }

    // MARK: - Indexing

    /// Brings the index up to date with the roots. Cancel the calling task to stop; work done so far is kept.
    package func update(progress: (@Sendable (SemanticIndexProgress) -> Void)? = nil) async throws {
        let policy = scope.current
        guard policy.enabled, !policy.roots.isEmpty, pass == nil else { return }
        try Task.checkCancellation()
        // Retry a failed read only when a new full pass can reconcile the current documents.
        if case .unavailable = state, refreshes.isEmpty { state = .unloaded }
        let current = Pass(policy: policy, refreshed: Set(refreshes.keys))
        pass = current
        defer { if pass === current { pass = nil } }

        guard await loadIfNeeded() else { throw CancellationError() }
        try checkPass(current)
        progress?(SemanticIndexProgress(phase: .scanning, indexedFiles: indexedFileCount))
        let scanned = await Self.scan(configuration, policy: policy, scope: scope)
        try checkPass(current)
        let changes = reconcile(scanned, in: current)
        do {
            try await index(changes, in: current, progress: progress)
        } catch {
            if pass === current { await save() }
            throw error
        }
        if library.hasChanges || writing != nil {
            progress?(SemanticIndexProgress(phase: .saving, processed: changes.count, total: changes.count, indexedFiles: indexedFileCount))
            await save()
        }
        try checkPass(current)
        progress?(SemanticIndexProgress(phase: .done, processed: changes.count, total: changes.count, indexedFiles: indexedFileCount))
    }

    private func checkPass(_ current: Pass) throws {
        try Task.checkCancellation()
        guard pass === current, scope.accepts(current.policy) else { throw CancellationError() }
    }

    private typealias Scan = (found: [String: FileStamp], dataless: Set<String>)
    private typealias Change = Dictionary<String, FileStamp>.Element

    private func reconcile(_ scanned: Scan, in current: Pass) -> [Change] {
        // A targeted refresh or deletion after the scan began owns that path for the rest of the pass.
        for path in library.paths where scanned.found[path] == nil && !Self.isDatalessOrInsideDataless(path, dataless: scanned.dataless) {
            if !current.refreshed.contains(path) { library.remove(path) }
        }
        return scanned.found.filter { path, stamp in
            guard !current.refreshed.contains(path) else { return false }
            return library.stamp(at: path) != stamp
        }
        .sorted { $0.value.modified > $1.value.modified }
    }

    private func index(_ changes: [Change], in current: Pass, progress: (@Sendable (SemanticIndexProgress) -> Void)?) async throws {
        for (index, (path, stamp)) in changes.enumerated() {
            try checkPass(current)
            guard !current.refreshed.contains(path) else { continue }
            let url = URL(filePath: path, directoryHint: .notDirectory)
            progress?(SemanticIndexProgress(phase: .indexing, processed: index, total: changes.count, indexedFiles: indexedFileCount, current: url))
            try checkPass(current)
            let record = await Self.process(url, stamp: stamp, configuration: configuration, embedder: indexEmbedder)
            try checkPass(current)
            if let record, !current.refreshed.contains(path), hasRoom(for: path) { library.store(record, at: path) }
            await checkpointIfDue()
            try checkPass(current)
            try await throttle()
        }
    }

    private func checkpointIfDue() async {
        if now() - lastSave >= Self.checkpointInterval { await save() }
    }

    private func hasRoom(for path: String) -> Bool {
        library.stamp(at: path) != nil || library.documentCount < configuration.maxFiles
    }

    private func claim(_ path: String, for request: UUID) {
        refreshes[path] = request
        pass?.refreshed.insert(path)
    }

    package func refresh(_ url: URL) async {
        await refresh([url], checkpoint: false)
    }

    package func refreshAndSave(_ urls: [URL]) async {
        await refresh(urls, checkpoint: true)
    }

    private func refresh(_ urls: [URL], checkpoint: Bool) async {
        let policy = scope.current
        guard !Task.isCancelled, policy.enabled else { return }
        let request = UUID()
        let started = generation
        // Claim the whole operation before the first suspension. A newer request wins even
        // for an item this batch hasn't reached yet.
        var targets: [(path: String, root: URL)] = []
        defer {
            for (path, _) in targets where refreshes[path] == request { refreshes[path] = nil }
        }
        for url in urls {
            guard !Task.isCancelled, scope.accepts(policy) else { return }
            let path = PathSpelling.short(url)
            guard let root = policy.root(for: path), path != root.path, refreshes[path] != request else { continue }
            claim(path, for: request)
            targets.append((path, root))
        }
        guard !targets.isEmpty, await loadIfNeeded() else { return }
        for (path, root) in targets {
            guard !Task.isCancelled, scope.accepts(policy), generation == started else { break }
            guard refreshes[path] == request else { continue }
            await refresh(path, root: root, request: request, policy: policy)
            if checkpoint, generation == started { await checkpointIfDue() }
        }
        if checkpoint, generation == started { await save() }
    }

    private func refresh(_ path: String, root: URL, request: UUID, policy: ContentIndexScope.Snapshot) async {
        func current() -> Bool { !Task.isCancelled && refreshes[path] == request && scope.accepts(policy) }
        let candidate = URL(filePath: path, directoryHint: .notDirectory)
        let decision = await Self.refreshCandidate(candidate, root: root, configuration: configuration)
        guard current() else { return }
        switch decision {
        case .skip, .skipDirectory, .directory: library.remove(path)
        case .dataless: return
        case .file(let stamp):
            guard hasRoom(for: path) else { return }
            let record = await Self.process(candidate, stamp: stamp, configuration: configuration, embedder: indexEmbedder)
            guard current() else { return }
            if let record, hasRoom(for: path) { library.store(record, at: path) }
        }
    }

    package func forget(_ url: URL) async {
        guard !Task.isCancelled else { return }
        let path = PathSpelling.short(url)
        let request = UUID()
        claim(path, for: request)
        defer { if refreshes[path] == request { refreshes[path] = nil } }
        guard await loadIfNeeded(), !Task.isCancelled, refreshes[path] == request else { return }
        library.remove(path)
    }

    private func throttle() async throws {
        var delay = configuration.throttle
        let info = ProcessInfo.processInfo
        if info.isLowPowerModeEnabled { delay *= 4 }
        switch info.thermalState {
        case .serious: delay += .seconds(2)
        case .critical: delay += .seconds(10)
        default: break
        }
        try await Task.sleep(for: delay)
    }

    // MARK: - Search

    private func beginSearch() -> UUID {
        idleRelease?.cancel()
        idleRelease = nil
        activeSearches += 1
        return generation
    }

    private func endSearch(_ request: UUID) {
        guard generation == request else { return }
        activeSearches -= 1
        guard activeSearches == 0 else { return }
        if releaseWhenIdle {
            releaseSearchCache()
            return
        }
        idleRelease = Task(priority: .utility) { [weak self, waitForIdle] in
            await waitForIdle()
            await self?.searchBecameIdle()
        }
    }

    /// Under memory pressure an in-flight query keeps its rows through snippet scoring.
    /// The last caller releases them without the usual grace period.
    package func releaseSearchCache() {
        idleRelease?.cancel()
        idleRelease = nil
        releaseWhenIdle = activeSearches > 0
        if !releaseWhenIdle { releaseSavedPassagesIfIdle() }
    }

    private func searchBecameIdle() {
        guard !Task.isCancelled else { return }
        idleRelease = nil
        releaseSavedPassagesIfIdle()
    }

    private func releaseSavedPassagesIfIdle() {
        guard writing == nil, reading == nil else { return }
        if activeSearches == 0, idleRelease == nil { library.releasePassages() }
        else { library.releaseText() }
    }

    /// Documents whose content best matches `text`, best first.
    package func search(_ text: String, in folder: URL? = nil, limit: Int = 20) async -> [SemanticHit] {
        let policy = scope.current
        guard !Task.isCancelled, policy.enabled else { return [] }
        let scopePath = folder.map(PathSpelling.short)
        if let scopePath, !policy.intersects(scopePath) { return [] }
        let request = beginSearch()
        defer { endSearch(request) }
        guard await loadForSearch(in: scopePath), request == generation else { return [] }
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !Task.isCancelled, !query.isEmpty, !library.corpus.files.isEmpty, limit > 0,
              let matches = await bestMatches(for: query, in: scopePath, policy: policy, limit: limit),
              isCurrent(request, policy) else { return [] }

        var hits: [(SemanticRanking.Candidate, SemanticHit)] = []
        let winners = matches.winners
        for start in stride(from: 0, to: winners.count, by: Self.excerptBatchSize) {
            guard isCurrent(request, policy) else { return [] }
            let batch = winners[start...].prefix(Self.excerptBatchSize)
            let passages = await excerpts(for: batch, request: request, policy: policy)
            for match in batch {
                guard isCurrent(request, policy) else { return [] }
                let candidate = match.candidate
                guard let file = library.corpus.files[candidate.path], file.revision == candidate.revision,
                      let passage = passages[candidate.path] else { continue }
                let snippet = await Self.snippet(passage.text, chunkStart: passage.start, pages: passage.pages,
                                                 terms: matches.terms, queryVector: matches.queryWordVector, embedder: queryEmbedder)
                guard isCurrent(request, policy) else { return [] }
                let hit = SemanticHit(url: URL(filePath: candidate.path, directoryHint: .notDirectory),
                                      title: file.title, score: match.score, snippet: snippet.text,
                                      highlights: snippet.highlights, page: snippet.page,
                                      semanticScore: match.semantic, keywordScore: candidate.keyword)
                hits.append((candidate, hit))
            }
        }
        guard isCurrent(request, policy) else { return [] }
        // An earlier hit can change while a later snippet is being scored.
        return hits.compactMap { candidate, hit in
            library.corpus.files[candidate.path]?.revision == candidate.revision ? hit : nil
        }
    }

    /// Release the query's full score arrays before waiting for snippets.
    private func bestMatches(for query: String, in folder: String?, policy: ContentIndexScope.Snapshot,
                             limit: Int) async -> SemanticRanking.Selection? {
        guard let ranking = await signals(for: query, in: folder, policy: policy) else { return nil }
        return ranking.select(in: library.corpus, limit: limit, minimumScore: configuration.minimumScore)
    }

    private static let excerptBatchSize = 32

    private func isCurrent(_ request: UUID, _ policy: ContentIndexScope.Snapshot) -> Bool {
        !Task.isCancelled && generation == request && scope.accepts(policy)
    }

    private struct Excerpts {
        var local: [String: SemanticPassage] = [:]
        var needed: [Int: SemanticPassage.Request] = [:]
    }

    private func selectExcerpts(_ winners: ArraySlice<SemanticRanking.Winner>) -> Excerpts {
        var selected = Excerpts()
        for match in winners {
            let candidate = match.candidate
            guard library.corpus.files[candidate.path]?.revision == candidate.revision else { continue }
            if let local = library.corpus.passage(at: candidate.path, position: match.position) {
                selected.local[candidate.path] = local
            } else if let saved = library.excerptRequest(at: candidate.path, position: match.position) {
                selected.needed[saved.id] = saved.request
            }
        }
        return selected
    }

    private func excerpts(for winners: ArraySlice<SemanticRanking.Winner>, request: UUID,
                          policy: ContentIndexScope.Snapshot) async -> [String: SemanticPassage] {
        // Retry one local checkpoint. Re-select only unchanged winners so a removed
        // document cannot cost its neighbors their snippets.
        for attempt in 0...1 {
            guard isCurrent(request, policy) else { return [:] }
            var selected = selectExcerpts(winners)
            guard !selected.needed.isEmpty else { return selected.local }
            let revision = library.revision
            do {
                let read = try await storage.passages(selected.needed, at: revision)
                selected.local.merge(read) { local, _ in local }
            } catch ContentIndexDatabase.Failure.changed {
                guard isCurrent(request, policy) else { return [:] }
                if library.revision == revision, let writing { await acknowledge(writing) }
                guard isCurrent(request, policy) else { return [:] }
                if attempt == 0, library.revision != revision { continue }
                if library.revision == revision, !library.hasChanges, writing == nil, pass == nil, refreshes.isEmpty {
                    invalidate()
                    state = .unloaded
                }
            } catch {
                if !Task.isCancelled { log.error("Could not read content matches: \(error.localizedDescription)") }
            }
            return selected.local
        }
        return [:]
    }

    /// Diagnostics: the raw signals behind a search, per document (best passage cosines, keyword score, name overlap).
    package func explain(_ text: String) async -> [(url: URL, word: Float, sentence: Float, keyword: Float, name: Float)] {
        let policy = scope.current
        guard !Task.isCancelled, policy.enabled else { return [] }
        let request = beginSearch()
        defer { endSearch(request) }
        guard await loadForSearch(in: nil), request == generation else { return [] }
        guard !Task.isCancelled, let signals = await signals(for: text, in: nil, policy: policy),
              generation == request, scope.accepts(policy) else { return [] }
        return signals.candidates.compactMap {
            guard !$0.path.isEmpty else { return nil }
            return (URL(fileURLWithPath: $0.path), $0.word, $0.sentence, $0.keyword, $0.name)
        }
    }

    private func signals(for query: String, in folder: String?, policy: ContentIndexScope.Snapshot) async -> SemanticRanking? {
        guard !Task.isCancelled, scope.accepts(policy) else { return nil }
        let request = generation
        let terms = Array(Set(Terms.normalize(query)))
        let embedding = await queryEmbedder.embed([query]).first ?? PassageEmbedding()
        guard !Task.isCancelled, request == generation, scope.accepts(policy) else { return nil }
        return SemanticRanking(terms: terms, embedding: embedding, corpus: library.corpus, folder: folder, policy: policy)
    }

    // MARK: - Snippets

    /// The sentence (or two) of a passage that best matches the query, with the matching words and its PDF page.
    package nonisolated static func snippet(_ text: String, chunkStart: Int, pages: [PageMark], terms: Set<String>, queryVector: [Float]?,
                                    embedder: Embedder) async -> (text: String, highlights: [String], page: Int?) {
        guard !Task.isCancelled else { return ("", [], nil) }
        let sentences = TextChunker.segments(text)
        guard !sentences.isEmpty else { return (String(text.prefix(220)), [], pages.first.map { Int($0.page) }) }
        // Each query word counts more when it is rare within the passage ("taper" beats "marathon" in a training plan).
        let stems = sentences.map { Set(Terms.normalize($0.text)) }
        var spread: [String: Int] = [:]
        for set in stems { for term in set where terms.contains(term) { spread[term, default: 0] += 1 } }
        var scores = stems.enumerated().map { index, set -> Float in
            set.intersection(terms).reduce(Float(0)) { $0 + 1 / Float(spread[$1] ?? 1) } + (sentences[index].text.count > 40 ? 0.05 : 0)
        }
        if scores.allSatisfy({ $0 < 0.5 }), let queryVector {
            // No shared words: pick by meaning instead (word vectors are cheap lookups).
            let embeddings = await embedder.embed(sentences.prefix(24).map(\.text), wordsOnly: true)
            guard !Task.isCancelled else { return ("", [], nil) }
            for (index, embedding) in embeddings.enumerated() {
                if let vector = embedding.word {
                    scores[index] = zip(vector, queryVector).reduce(0) { $0 + $1.0 * $1.1 }
                }
            }
        }
        // Best pair of neighbouring sentences: an answer often spans two ("Viewing Saturday…" + "Bring proof of income…").
        let windowScores = scores.indices.map { scores[$0] + (scores.indices.contains($0 + 1) ? scores[$0 + 1] * 0.9 : 0) }
        let bestIndex = windowScores.indices.max { (windowScores[$0], -$0) < (windowScores[$1], -$1) } ?? 0
        var picked = sentences[bestIndex].text
        var next = bestIndex + 1
        while picked.count < 140, next < sentences.count {
            picked += "\n" + sentences[next].text
            next += 1
        }
        var snippet = trim(displayText(picked), around: terms, limit: 240)
        if bestIndex > 0 || chunkStart > 0, !snippet.hasPrefix("…") { snippet = "…" + snippet }
        let offset = sentences[bestIndex].start
        let page = pages.last(where: { Int($0.offset) <= offset }) ?? pages.first
        return (snippet, highlights(in: snippet, terms: terms), page.map { Int($0.page) })
    }

    /// Passage text as prose: Markdown markers and table pipes removed, lines joined.
    package nonisolated static func displayText(_ text: String) -> String {
        var lines: [String] = []
        for raw in text.split(separator: "\n") {
            var line = raw.trimmingCharacters(in: .whitespaces)
            if line.allSatisfy({ "|-: ".contains($0) }) { continue }  // table rule
            while line.hasPrefix("#") { line.removeFirst() }
            for marker in ["- [ ] ", "- [x] ", "* ", "- ", "> "] where line.hasPrefix(marker) { line.removeFirst(marker.count) }
            line = line.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "__", with: "").replacingOccurrences(of: "`", with: "")
            if line.hasPrefix("|") {
                line = line.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " · ")
            }
            line = line.trimmingCharacters(in: .whitespaces)
            if !line.isEmpty { lines.append(line) }
        }
        return lines.joined(separator: " ")
    }

    private nonisolated static func trim(_ text: String, around terms: Set<String>, limit: Int) -> String {
        guard limit > 0 else { return "" }
        guard text.count > limit else { return text }
        let words = text.split(separator: " ", omittingEmptySubsequences: true)
        let firstMatch = words.firstIndex { word in Terms.normalize(String(word)).contains(where: terms.contains) } ?? 0
        var start = max(0, firstMatch - 8)
        var output = words[start...].joined(separator: " ")
        while output.count > limit, start < firstMatch {
            start += 1
            output = words[start...].joined(separator: " ")
        }
        if output.count > limit {
            output = String(output.prefix(limit))
            if let space = output.lastIndex(of: " ") { output = String(output[..<space]) }
            output += "…"
        }
        return (start > 0 ? "…" : "") + output
    }

    package nonisolated static func highlights(in text: String, terms: Set<String>) -> [String] {
        var seen: Set<String> = []
        var words: [String] = []
        for word in Terms.words(text) {
            let w = String(word)
            guard let stem = Terms.normalize(w).first, terms.contains(stem), seen.insert(w.lowercased()).inserted else { continue }
            words.append(w)
        }
        return words
    }

    // MARK: - Scanning and processing (off the actor)

    private nonisolated enum Candidate: Sendable { case file(FileStamp), directory, dataless, skipDirectory, skip }

    private nonisolated static let candidateKeys: Set<URLResourceKey> = [
        .isRegularFileKey, .isDirectoryKey, .isPackageKey, .isHiddenKey, .isSymbolicLinkKey,
        .fileSizeKey, .contentModificationDateKey, .contentTypeKey,
    ]

    private nonisolated static func isBuildOutput(_ folder: URL) -> Bool {
        guard let isMarker = IndexFolderKind.markerForBuildOutput(named: folder.lastPathComponent),
              let siblings = FileManager.default.enumerator(at: folder.deletingLastPathComponent(),
                  includingPropertiesForKeys: [], options: .skipsSubdirectoryDescendants) else { return false }
        for case let item as URL in siblings {
            if Task.isCancelled { return false }
            if !item.hasDirectoryPath && isMarker(item.lastPathComponent) { return true }
        }
        return false
    }

    private nonisolated static func classify(_ url: URL, configuration: Configuration, isRoot: Bool = false) -> Candidate {
        guard !url.lastPathComponent.hasPrefix("."), let values = try? url.resourceValues(forKeys: candidateKeys),
              values.isHidden != true, values.isSymbolicLink != true else { return .skip }
        if values.isDirectory == true, values.isPackage != true {
            if configuration.isDataless(url) { return .dataless }
            if configuration.excludedFolderNames.contains(url.lastPathComponent)
                || (configuration.skipsRepositories && FileManager.default.fileExists(atPath: url.appending(path: ".git").path))
                || (!isRoot && isBuildOutput(url)) {
                return .skipDirectory
            }
            return .directory
        }
        let rtfd = values.isPackage == true && url.pathExtension.lowercased() == "rtfd"
        guard values.isRegularFile == true || rtfd,
              TextExtractor.canExtract(url, contentType: values.contentType, options: configuration.extraction) else { return .skip }
        if isDataless(url, isPackage: rtfd, configuration: configuration) { return .dataless }
        guard let stamp = rtfd ? stamp(url) : FileStamp(values) else { return .skip }
        return .file(stamp)
    }

    @concurrent private static func refreshCandidate(_ url: URL, root: URL, configuration: Configuration) async -> Candidate {
        DatalessFile.withoutMaterializing {
            let components = url.pathComponents.dropFirst(root.pathComponents.count)
            switch classify(root, configuration: configuration, isRoot: true) {
            case .directory: break
            case .dataless: return .dataless
            default: return .skip
            }
            var cursor = root
            for part in components.dropLast() {
                cursor.appendPathComponent(part, isDirectory: true)
                switch classify(cursor, configuration: configuration) {
                case .directory: continue
                case .dataless: return .dataless
                default: return .skip
                }
            }
            return classify(url, configuration: configuration)
        }
    }

    @concurrent private static func scan(_ configuration: Configuration, policy: ContentIndexScope.Snapshot,
                                         scope: ContentIndexScope) async -> Scan {
        DatalessFile.withoutMaterializing {
            var found: [String: FileStamp] = [:]
            var dataless: Set<String> = []
            for root in policy.roots where !policy.excluded.covers(root.path) {
                switch classify(root, configuration: configuration, isRoot: true) {
                case .directory: break
                case .dataless: dataless.insert(root.path); continue
                default: continue
                }
                guard let entries = FileManager.default.enumerator(at: root, includingPropertiesForKeys: Array(candidateKeys),
                    options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
                for case let url as URL in entries {
                    guard !Task.isCancelled, scope.accepts(policy), found.count < configuration.maxFiles else { return (found, dataless) }
                    let path = PathSpelling.short(url)
                    if policy.excluded.covers(path) {
                        if url.hasDirectoryPath { entries.skipDescendants() }
                        continue
                    }
                    switch classify(url, configuration: configuration) {
                    case .directory: continue
                    case .skip: continue
                    case .skipDirectory: entries.skipDescendants()
                    case .dataless:
                        dataless.insert(path)
                        if url.hasDirectoryPath { entries.skipDescendants() }
                    case .file(let stamp): found[path] = stamp
                    }
                }
            }
            return (found, dataless)
        }
    }

    private nonisolated static func isDataless(_ url: URL, isPackage: Bool, configuration: Configuration) -> Bool {
        isPackage ? DatalessFile.containsDataless(url, isDataless: configuration.isDataless) : configuration.isDataless(url)
    }

    private nonisolated static func isDatalessOrInsideDataless(_ path: String, dataless: Set<String>) -> Bool {
        guard !dataless.isEmpty else { return false }
        if dataless.contains(path) { return true }
        var current = path
        while let slash = current.lastIndex(of: "/"), slash > current.startIndex {
            current = String(current[..<slash])
            if dataless.contains(current) { return true }
        }
        return false
    }

    package nonisolated static func stamp(_ url: URL) -> FileStamp? {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isPackageKey]) else { return nil }
        if values.isPackage == true {
            // Packages (RTFD): the newest member decides, since editors may rewrite one file inside.
            let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
            let members = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: keys)) ?? []
            let stamps = members.compactMap { try? $0.resourceValues(forKeys: Set(keys)) }
            let size = stamps.map { Int64($0.fileSize ?? 0) }.saturatingSum
            let modified = stamps.compactMap(\.contentModificationDate).max() ?? values.contentModificationDate
            return modified.map { FileStamp(size: size, modified: $0.timeIntervalSinceReferenceDate) }
        }
        return FileStamp(values)
    }

    @concurrent
    private static func process(_ url: URL, stamp: FileStamp, configuration: Configuration, embedder: Embedder) async -> IndexedFile.Pending? {
        let isRTFD = url.pathExtension.lowercased() == "rtfd"
        guard !Task.isCancelled, !isDataless(url, isPackage: isRTFD, configuration: configuration) else { return nil }
        guard let extracted = await TextExtractor.extract(url, options: configuration.extraction),
              !Task.isCancelled else {
            // Never save a stamp for a dataless cloud file: downloading it later does not change its size or mtime.
            guard !isDataless(url, isPackage: isRTFD, configuration: configuration) else { return nil }
            // Remember unreadable files too, so they aren't retried until they change.
            return IndexedFile.Pending(stamp: stamp, title: nil, chunks: [])
        }
        let pieces = TextChunker.chunks(extracted.text, target: configuration.chunkSize, overlap: configuration.chunkOverlap,
                                        maxChunks: configuration.maxChunksPerFile)
        // A little context in every passage: the title or file name often carries the topic ("Invoice", "Lease").
        let context = extracted.title ?? url.deletingPathExtension().lastPathComponent
        let embeddings = await embedder.embed(pieces.map { context + ". " + $0.text })
        var chunks: [IndexedFile.Pending.Chunk] = []
        for (piece, embedding) in zip(pieces, embeddings) {
            let counted = Dictionary(Terms.normalize(context + " " + piece.text).map { (Terms.hash($0), 1) }, uniquingKeysWith: +)
            let terms = counted.keys.sorted()
            var pages: [PageMark] = []
            for offset in piece.offsets {
                guard let page = extracted.page(atUTF16Offset: offset.inSource) else { break }
                if pages.last.map({ Int($0.page) != page }) ?? true { pages.append(PageMark(offset: UInt32(offset.inChunk), page: UInt32(page))) }
            }
            chunks.append(.init(text: piece.text, start: piece.start, pages: pages, terms: terms,
                                counts: terms.map { UInt8(min(255, counted[$0] ?? 1)) }, length: counted.values.reduce(0, +),
                                word: embedding.word.map(Half.encode), sentence: embedding.sentence.map(Half.encode)))
        }
        return IndexedFile.Pending(stamp: stamp, title: extracted.title, chunks: chunks)
    }

    // MARK: - Persistence

    private func loadIfNeeded(_ detail: SemanticDetail = .catalog) async -> Bool {
        let request = generation
        if case .unloaded = state {
            guard await read(detail) == .ready, request == generation, !Task.isCancelled else { return false }
        }
        switch state {
        case .unloaded, .resetting: return false
        case .unavailable, .failedReset, .ready: return true
        }
    }

    private func loadForSearch(in folder: String?) async -> Bool {
        let request = generation
        guard await loadIfNeeded(folder == nil ? .passages : .catalog) else { return false }
        // A query may have shared startup's catalog or another folder's read. Reconsider
        // just the missing documents after each shared read.
        var retryAll = false
        while let detail = library.passagesNeeded(in: retryAll ? nil : folder) {
            guard request == generation, !Task.isCancelled else { return false }
            switch await read(detail) {
            case .failed: return false
            case .retryAll: retryAll = true
            case .ready: break
            }
        }
        return request == generation && !Task.isCancelled
    }

    private func read(_ detail: SemanticDetail) async -> Load.Outcome {
        let reader = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(returning: .failed); return }
                let load = currentLoad(detail)
                load.readers[reader] = continuation
            }
        } onCancel: {
            Task { [weak self] in await self?.cancelReader(reader) }
        }
    }

    private func currentLoad(_ detail: SemanticDetail) -> Load {
        if let reading { return reading }
        let id = UUID()
        let priority: TaskPriority = activeSearches == 0 ? .utility : .userInitiated
        let load = Load(id: id, detail: detail, task: Task.detached(priority: priority) { [weak self, storage] in
            let result = Result { try storage.load(detail) }
            await self?.finishLoad(id, result)
        })
        load.revisions.append(library.revision)
        reading = load
        return load
    }

    private func cancelReader(_ id: UUID) {
        guard let load = reading, let reader = load.readers.removeValue(forKey: id) else { return }
        if load.readers.isEmpty {
            reading = nil
            load.task.cancel()
        }
        reader.resume(returning: .failed)
    }

    private func finishLoad(_ id: UUID, _ result: consuming Result<SemanticLibrary, Error>) async {
        guard let load = reading, load.id == id else { return }
        do {
            let loaded = try result.get()
            // SQL can already expose our new revision before the saving task gets back to this actor.
            if let writing, !load.revisions.contains(loaded.revision) {
                await acknowledge(writing)
                guard reading === load else { return }
            }
            if case .ready = state {
                try restorePassages(from: loaded, during: load)
            } else {
                library = loaded
                state = .ready
            }
            reading = nil
            releaseSavedPassagesIfIdle()
            load.finish(.ready)
        } catch {
            reading = nil
            // A failed initial read allows in-memory indexing but never overwrites the store.
            // A failed passage read leaves the existing catalog and outstanding edits intact.
            log.error("Could not load content index: \(error.localizedDescription)")
            if case .unloaded = state {
                state = .unavailable
                load.finish(.ready)
            } else {
                if case .selected = load.detail, error is ContentIndexDatabase.Failure || error is DecodingError {
                    load.finish(.retryAll)
                } else {
                    load.finish(.failed)
                }
            }
        }
    }

    private func restorePassages(from loaded: consuming SemanticLibrary, during load: Load) throws {
        if case .selected = load.detail {
            guard load.revisions.contains(loaded.revision) else { throw ContentIndexDatabase.Failure.changed }
            try library.restoreSelection(from: loaded)
            return
        }
        // An authoritative read can replace a clean catalog. Preserve any active
        // scoped hits from this revision when another query expands to all documents.
        if load.revisions.count == 1, !library.hasChanges, writing == nil, pass == nil, refreshes.isEmpty,
           library.corpus.files.isEmpty || loaded.revision != library.revision {
            library = loaded
            return
        }
        guard load.revisions.contains(loaded.revision) else { throw ContentIndexDatabase.Failure.changed }
        try library.restorePassages(from: loaded)
    }

    private func currentWrite() throws -> Write {
        if let writing { return writing }
        let checkpoint = try library.takeCheckpoint()
        // The pass may already be cancelled. A checkpoint of finished work has its own lifetime.
        let task = Task.detached(priority: .utility) { [storage] in try storage.commit(checkpoint) }
        let write = Write(checkpoint: checkpoint, task: task)
        writing = write
        return write
    }

    @discardableResult
    package func save() async -> Bool {
        guard case .ready = state else { return !library.hasChanges }
        let request = generation
        while library.hasChanges || writing != nil {
            let write: Write
            do {
                write = try currentWrite()
            } catch {
                lastSave = now()
                log.error("Could not prepare content index: \(error.localizedDescription)")
                return false
            }
            guard await acknowledge(write), request == generation else { return false }
        }
        return true
    }

    @discardableResult
    private func acknowledge(_ write: Write) async -> Bool {
        let result = await write.task.result
        if writing?.task == write.task { finish(write, result) }
        if case .failure = result { return false }
        return true
    }

    private func finish(_ write: Write, _ result: Result<ContentIndexDatabase.Revision, Error>) {
        writing = nil
        lastSave = now()
        switch result {
        case .success(let revision):
            reading?.revisions.append(revision)
            library.committed(write.checkpoint, as: revision)
            if !library.hasChanges { releaseSavedPassagesIfIdle() }
        case .failure(ContentIndexDatabase.Failure.changed):
            // Another copy committed or cleared the store. A stale writer must reload the winner
            // and reconcile against the filesystem before it can make further changes.
            invalidate()
            state = .unloaded
            log.notice("Another copy changed the content index")
        case .failure(let error):
            library.retry(write.checkpoint)
            releaseSavedPassagesIfIdle()
            log.error("Could not save content index: \(error.localizedDescription)")
        }
    }

    private func invalidate() {
        generation = UUID()
        reading?.task.cancel()
        reading?.finish(.failed)
        reading = nil
        idleRelease?.cancel()
        idleRelease = nil
        activeSearches = 0
        releaseWhenIdle = false
        pass = nil
        refreshes = [:]
        writing = nil
        library = SemanticLibrary(sentences: configuration.sentenceEmbeddings)
    }

    @discardableResult
    package func reset() async -> Bool {
        let task: Task<Void, Error>
        if case .resetting(let existing) = state {
            task = existing
        } else {
            let reading = self.reading?.task
            let write = writing?.task
            invalidate()
            write?.cancel()
            task = Task.detached(priority: .utility) { [storage] in
                await reading?.value
                _ = await write?.result
                try storage.remove()
            }
            state = .resetting(task)
        }
        let result = await task.result
        if case .resetting(let current) = state, current == task {
            lastSave = now()
            switch result {
            case .success:
                state = .ready
            case .failure(let error):
                state = .failedReset
                log.error("Could not remove content index: \(error.localizedDescription)")
            }
        }
        if case .failure = result { return false }
        return true
    }

    @concurrent nonisolated package func storeSize() async -> Int64 {
        (try? storage.size()) ?? 0
    }
}
