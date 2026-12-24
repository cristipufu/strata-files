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
        package var excludedFolderNames: Set<String> = [
            "node_modules", ".git", "build", ".build", "DerivedData", "Pods", "Carthage", "vendor", "__pycache__", ".venv",
            "venv", "target", "dist", "Library",
        ]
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
        let id: UUID
        let task: Task<Void, Never>
        var readers: [UUID: CheckedContinuation<Bool, Never>] = [:]

        init(id: UUID, task: Task<Void, Never>) {
            self.id = id
            self.task = task
        }

        func finish(_ accepted: Bool) {
            let waiting = readers.values
            readers.removeAll()
            for reader in waiting { reader.resume(returning: accepted) }
        }
    }

    private enum State {
        case unloaded
        case loading(Load)
        case ready
        case unavailable
        case failedReset
        case resetting(Task<Void, Error>)
    }

    private let storage: any SemanticStorage
    private var library: SemanticLibrary
    private var state: State = .unloaded
    private var writing: Write?
    private var generation = UUID()
    private var pass: Pass?
    private var refreshes: [String: UUID] = [:]
    private static let checkpointInterval: Duration = .seconds(30)
    private let log = Logger(subsystem: "dev.strata.app", category: "content-index")
    private let now: @Sendable () -> ContinuousClock.Instant
    private var lastSave: ContinuousClock.Instant

    package init(configuration: Configuration, indexEmbedder: Embedder? = nil, queryEmbedder: Embedder? = nil,
                 now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        self.init(configuration: configuration, storage: SemanticDocumentStore(configuration: configuration),
                  indexEmbedder: indexEmbedder, queryEmbedder: queryEmbedder, now: now)
    }

    init(configuration: Configuration, storage: any SemanticStorage, indexEmbedder: Embedder? = nil,
         queryEmbedder: Embedder? = nil, now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        scope = ContentIndexScope(roots: configuration.roots)
        self.configuration = configuration
        self.storage = storage
        self.now = now
        lastSave = now()
        library = SemanticLibrary(sentences: configuration.sentenceEmbeddings)
        self.indexEmbedder = indexEmbedder ?? Embedder(label: "dev.strata.semantic.index", qos: .utility, sentences: configuration.sentenceEmbeddings)
        self.queryEmbedder = queryEmbedder ?? Embedder(label: "dev.strata.semantic.query", qos: .userInitiated, sentences: configuration.sentenceEmbeddings)
    }

    package var indexedFileCount: Int { library.corpus.indexedFileCount }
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
        for path in library.corpus.files.keys where scanned.found[path] == nil && !Self.isDatalessOrInsideDataless(path, dataless: scanned.dataless) {
            if !current.refreshed.contains(path) { library.remove(path) }
        }
        return scanned.found.filter { path, stamp in
            guard !current.refreshed.contains(path) else { return false }
            guard let existing = library.corpus.files[path] else { return true }
            return existing.size != stamp.size || existing.modified != stamp.modified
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
        library.corpus.files[path] != nil || library.corpus.files.count < configuration.maxFiles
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

    /// Documents whose content best matches `text`, best first.
    package func search(_ text: String, in folder: URL? = nil, limit: Int = 20) async -> [SemanticHit] {
        let policy = scope.current
        guard !Task.isCancelled, policy.enabled else { return [] }
        let request = generation
        guard await loadIfNeeded(), request == generation else { return [] }
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !Task.isCancelled, !query.isEmpty, !library.corpus.files.isEmpty, limit > 0,
              let signals = await signals(for: query, in: folder.map(PathSpelling.short), policy: policy),
              generation == request, scope.accepts(policy) else { return [] }

        var ranked: [(candidate: QuerySignals.Candidate, score: Float, semantic: Float)] = []
        for candidate in signals.candidates {
            guard !Task.isCancelled else { return [] }
            let semantic = signals.semantic(word: candidate.word, sentence: candidate.sentence)
            // Some shared words, or clearly closer in meaning than the rest of the collection.
            let relevant = candidate.keyword >= 0.12 || candidate.name > 0 || signals.isClearlyRelated(word: candidate.word)
            let score = Self.blend(semantic: semantic, keyword: candidate.keyword, nameBonus: candidate.name)
            if relevant, score >= configuration.minimumScore { ranked.append((candidate, score, semantic)) }
        }
        ranked.sort { $0.score > $1.score }

        var hits: [(QuerySignals.Candidate, SemanticHit)] = []
        for match in ranked.prefix(limit) {
            guard !Task.isCancelled else { return [] }
            let candidate = match.candidate
            guard let file = library.corpus.files[candidate.path], file.revision == candidate.revision,
                  // The passage to quote: best blend of meaning and wording within this document.
                  let chunk = file.chunks.max(by: { signals.chunkScore($0) < signals.chunkScore($1) }) else { continue }
            let snippet = await Self.snippet(chunk.text, chunkStart: chunk.start, pages: chunk.pages, terms: Set(signals.terms),
                                             queryVector: signals.queryWordVector, embedder: queryEmbedder)
            guard !Task.isCancelled, generation == request, scope.accepts(policy) else { return [] }
            let hit = SemanticHit(url: URL(filePath: candidate.path, directoryHint: .notDirectory),
                                  title: file.title, score: match.score, snippet: snippet.text,
                                  highlights: snippet.highlights, page: snippet.page,
                                  semanticScore: match.semantic, keywordScore: candidate.keyword)
            hits.append((candidate, hit))
        }
        guard scope.accepts(policy), !Task.isCancelled else { return [] }
        // An earlier hit can change while a later snippet is being scored.
        return hits.compactMap { candidate, hit in
            library.corpus.files[candidate.path]?.revision == candidate.revision ? hit : nil
        }
    }

    /// Diagnostics: the raw signals behind a search, per document (best passage cosines, keyword score, name overlap).
    package func explain(_ text: String) async -> [(url: URL, word: Float, sentence: Float, keyword: Float, name: Float)] {
        let policy = scope.current
        guard !Task.isCancelled, policy.enabled else { return [] }
        let request = generation
        guard await loadIfNeeded(), request == generation else { return [] }
        guard !Task.isCancelled, let signals = await signals(for: text, in: nil, policy: policy),
              generation == request, scope.accepts(policy) else { return [] }
        return signals.candidates.compactMap {
            guard !$0.path.isEmpty else { return nil }
            return (URL(fileURLWithPath: $0.path), $0.word, $0.sentence, $0.keyword, $0.name)
        }
    }

    private func signals(for query: String, in folder: String?, policy: ContentIndexScope.Snapshot) async -> QuerySignals? {
        guard !Task.isCancelled, scope.accepts(policy) else { return nil }
        let request = generation
        let terms = Array(Set(Terms.normalize(query)))
        let embedding = await queryEmbedder.embed([query]).first ?? PassageEmbedding()
        guard !Task.isCancelled, request == generation, scope.accepts(policy) else { return nil }
        let (wordCosines, sentenceCosines) = library.corpus.similarities(to: embedding)
        guard !Task.isCancelled else { return nil }
        let eligible = library.corpus.files.filter { path, file in
            !file.chunks.isEmpty && policy.root(for: path) != nil
                && (folder.map { ContentIndexScope.Snapshot.contains(path, in: $0) } ?? true)
        }
        let keyword = KeywordScorer(terms: terms, files: eligible)
        var candidates: [QuerySignals.Candidate] = []
        for (path, file) in eligible {
            guard !Task.isCancelled else { return nil }
            let name = keyword.nameOverlap(URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent, title: file.title)
            candidates.append(.init(path: path, revision: file.revision, word: file.chunks.map { wordCosines[safe: $0.row] }.max() ?? 0,
                                    sentence: file.chunks.map { sentenceCosines[safe: $0.row] }.max() ?? 0,
                                    keyword: file.chunks.map(keyword.score).max() ?? 0, name: name))
        }
        return QuerySignals(terms: terms, queryWordVector: embedding.word, candidates: candidates,
                            wordCosines: wordCosines, sentenceCosines: sentenceCosines, keyword: keyword)
    }

    /// Everything computed once per query.
    private nonisolated struct QuerySignals {
        struct Candidate {
            let path: String
            let revision: UUID
            let word: Float
            let sentence: Float
            let keyword: Float
            let name: Float
        }

        let terms: [String]
        let queryWordVector: [Float]?
        let candidates: [Candidate]
        let wordCosines: [Float]
        let sentenceCosines: [Float]
        let keyword: KeywordScorer
        let wordCalibration: Calibration
        let sentenceCalibration: Calibration?

        init(terms: [String], queryWordVector: [Float]?, candidates: [Candidate], wordCosines: [Float], sentenceCosines: [Float],
             keyword: KeywordScorer) {
            self.terms = terms
            self.queryWordVector = queryWordVector
            self.candidates = candidates
            self.wordCosines = wordCosines
            self.sentenceCosines = sentenceCosines
            self.keyword = keyword
            wordCalibration = Calibration(candidates.map(\.word), prior: Calibration.wordPrior, minimumSpread: Calibration.wordSpread)
            sentenceCalibration = sentenceCosines.isEmpty ? nil
                : Calibration(candidates.map(\.sentence), prior: Calibration.sentencePrior, minimumSpread: Calibration.sentenceSpread)
        }

        func semantic(word: Float, sentence: Float) -> Float {
            let fromWords = queryWordVector == nil ? nil : wordCalibration.semantic(word)
            let fromSentences = sentenceCalibration?.semantic(sentence)
            switch (fromWords, fromSentences) {
            case let (w?, s?): return 0.75 * w + 0.25 * s
            case let (w?, nil): return w
            case let (nil, s?): return s
            default: return 0
            }
        }

        func isClearlyRelated(word: Float) -> Bool {
            queryWordVector != nil && wordCalibration.isClearlyRelated(word)
        }

        func chunkScore(_ chunk: IndexedFile.Chunk) -> Float {
            SemanticIndex.blend(semantic: semantic(word: wordCosines[safe: chunk.row], sentence: sentenceCosines[safe: chunk.row]),
                                keyword: keyword.score(chunk), nameBonus: 0)
        }
    }

    /// Embedding cosines depend on the query (a short query scores low against everything), so each document is measured
    /// against the collection's typical score for this query rather than on an absolute scale.
    package nonisolated struct Calibration {
        package static let wordPrior: Float = 0.45
        package static let wordSpread: Float = 0.25
        package static let sentencePrior: Float = 0.1
        package static let sentenceSpread: Float = 0.25

        package let typical: Float
        package let spread: Float

        package init(_ cosines: [Float], prior: Float, minimumSpread: Float) {
            let sorted = cosines.sorted()
            let median = sorted.isEmpty ? prior : sorted[sorted.count / 2]
            // Small collections give a noisy median; lean on the usual unrelated level until there are enough documents.
            let weight = Float(sorted.count) / Float(sorted.count + 8)
            typical = weight * median + (1 - weight) * prior
            spread = max((sorted.last ?? 0) - typical, minimumSpread)
        }

        package func semantic(_ cosine: Float) -> Float { min(1, max(0, (cosine - typical) / spread)) }

        package func isClearlyRelated(_ cosine: Float) -> Bool { cosine - typical >= 0.6 * spread }
    }

    package nonisolated static func blend(semantic: Float, keyword: Float, nameBonus: Float) -> Float {
        min(1, 0.6 * semantic + 0.4 * keyword.squareRoot() + 0.1 * nameBonus)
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

    private nonisolated static func classify(_ url: URL, configuration: Configuration) -> Candidate {
        guard !url.lastPathComponent.hasPrefix("."), let values = try? url.resourceValues(forKeys: candidateKeys),
              values.isHidden != true, values.isSymbolicLink != true else { return .skip }
        if values.isDirectory == true, values.isPackage != true {
            if configuration.isDataless(url) { return .dataless }
            if configuration.excludedFolderNames.contains(url.lastPathComponent)
                || (configuration.skipsRepositories && FileManager.default.fileExists(atPath: url.appending(path: ".git").path)) {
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
            switch classify(root, configuration: configuration) {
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
                switch classify(root, configuration: configuration) {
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

    private func loadIfNeeded() async -> Bool {
        switch state {
        case .unloaded, .loading: break
        case .ready, .unavailable, .failedReset: return true
        case .resetting: return false
        }

        let reader = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(returning: false); return }
                let load = currentLoad()
                load.readers[reader] = continuation
            }
        } onCancel: {
            Task { [weak self] in await self?.cancelReader(reader) }
        }
    }

    private func currentLoad() -> Load {
        if case .loading(let load) = state { return load }
        let id = UUID()
        let load = Load(id: id, task: Task.detached(priority: .utility) { [weak self, storage] in
            let result = Result { try storage.load() }
            await self?.finishLoad(id, result)
        })
        state = .loading(load)
        return load
    }

    private func cancelReader(_ id: UUID) {
        guard case .loading(let load) = state, let reader = load.readers.removeValue(forKey: id) else { return }
        if load.readers.isEmpty {
            state = .unloaded
            load.task.cancel()
        }
        reader.resume(returning: false)
    }

    private func finishLoad(_ id: UUID, _ result: Result<SemanticLibrary, Error>) {
        guard case .loading(let load) = state, load.id == id else { return }
        switch result {
        case .success(let loaded):
            library = loaded
            state = .ready
        case .failure(let error):
            // A failed read is never permission to overwrite the previous store.
            state = .unavailable
            log.error("Could not load content index: \(error.localizedDescription)")
        }
        load.finish(true)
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
            let result = await write.task.result
            guard request == generation else { return false }
            if writing?.task == write.task { finish(write, result) }
            if case .failure = result { return false }
        }
        return true
    }

    private func finish(_ write: Write, _ result: Result<ContentIndexDatabase.Revision, Error>) {
        writing = nil
        lastSave = now()
        switch result {
        case .success(let revision):
            library.committed(write.checkpoint, as: revision)
        case .failure(ContentIndexDatabase.Failure.changed):
            // Another copy committed or cleared the store. A stale writer must reload the winner
            // and reconcile against the filesystem before it can make further changes.
            invalidate()
            state = .unloaded
            log.notice("Another copy changed the content index")
        case .failure(let error):
            library.retry(write.checkpoint)
            log.error("Could not save content index: \(error.localizedDescription)")
        }
    }

    private func invalidate() {
        generation = UUID()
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
            let reading: Task<Void, Never>?
            if case .loading(let load) = state {
                reading = load.task
                load.finish(false)
            } else {
                reading = nil
            }
            let write = writing?.task
            invalidate()
            reading?.cancel()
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

private nonisolated extension Array where Element == Float {
    subscript(safe index: Int) -> Float { indices.contains(index) ? self[index] : 0 }
}

// MARK: - Keyword scoring

/// BM25 over passages, using the term hashes stored with each passage.
private nonisolated struct KeywordScorer {
    let terms: [String]
    let hashes: [UInt32]
    let idf: [Float]
    let averageLength: Float
    let maximum: Float
    private let k1: Float = 1.2
    private let b: Float = 0.75

    init(terms: [String], files: [String: IndexedFile]) {
        self.terms = terms
        hashes = terms.map(Terms.hash)
        var documentFrequency = [Int](repeating: 0, count: terms.count)
        var passages = 0
        var totalLength = 0
        for file in files.values {
            if Task.isCancelled { break }
            for chunk in file.chunks {
                passages += 1
                let (nextTotal, overflow) = totalLength.addingReportingOverflow(chunk.length)
                totalLength = overflow ? .max : nextTotal
                for (index, hash) in hashes.enumerated() where chunk.count(of: hash) > 0 { documentFrequency[index] += 1 }
            }
        }
        let n = Float(max(passages, 1))
        idf = documentFrequency.map { df in log(1 + (n - Float(df) + 0.5) / (Float(df) + 0.5)) }
        averageLength = Float(totalLength) / n
        maximum = idf.reduce(0, +) * (k1 + 1)
    }

    /// 0…1: the share of the best possible score (every query word, repeated often).
    func score(_ chunk: IndexedFile.Chunk) -> Float {
        guard maximum > 0 else { return 0 }
        var total: Float = 0
        let norm = k1 * (1 - b + b * Float(chunk.length) / max(averageLength, 1))
        for (index, hash) in hashes.enumerated() {
            let tf = Float(chunk.count(of: hash))
            guard tf > 0 else { continue }
            total += idf[index] * tf * (k1 + 1) / (tf + norm)
        }
        return total / maximum
    }

    /// Share of query words found in the file name or title.
    func nameOverlap(_ name: String, title: String?) -> Float {
        guard !terms.isEmpty else { return 0 }
        let stems = Set(Terms.normalize(name + " " + (title ?? "")))
        return Float(terms.filter(stems.contains).count) / Float(terms.count)
    }
}
