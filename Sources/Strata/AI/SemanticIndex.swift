import Accelerate
import Foundation
import NaturalLanguage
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

    private var files: [String: IndexedFile] = [:]
    /// Passage vectors by row (Float16). Rows of deleted passages are recycled.
    private var wordRows = VectorRows(dimension: Embedder.wordDimension)
    private var sentenceRows: VectorRows
    private var rowCount = 0
    private var freeRows: [Int] = []
    private var loaded = false
    private var loading = false
    private let loadWaiters = Waiters()
    private var updating = false
    private var unsavedPaths: Set<String> = []
    private var saved: SavedIndex?
    private static let checkpointInterval: Duration = .seconds(30)
    private let log = Logger(subsystem: "dev.strata.app", category: "content-index")
    private let now: @Sendable () -> ContinuousClock.Instant
    private var lastSave: ContinuousClock.Instant

    package init(configuration: Configuration, indexEmbedder: Embedder? = nil, queryEmbedder: Embedder? = nil,
                 now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        scope = ContentIndexScope(roots: configuration.roots)
        self.configuration = configuration
        self.now = now
        lastSave = now()
        // Disabled sentence embeddings keep an empty matrix, including while loading or recycling passage rows.
        sentenceRows = VectorRows(dimension: configuration.sentenceEmbeddings ? Embedder.sentenceDimension : 0)
        self.indexEmbedder = indexEmbedder ?? Embedder(label: "dev.strata.semantic.index", qos: .utility, sentences: configuration.sentenceEmbeddings)
        self.queryEmbedder = queryEmbedder ?? Embedder(label: "dev.strata.semantic.query", qos: .userInitiated, sentences: configuration.sentenceEmbeddings)
    }

    /// Maintained with the records so progress does not traverse the entire index after every document.
    package private(set) var indexedFileCount = 0

    /// Reserved vector storage, including reusable rows, for memory measurements.
    package var vectorStorageBytes: (word: Int, sentence: Int) { (wordRows.storageBytes, sentenceRows.storageBytes) }

    // MARK: - Indexing

    /// Brings the index up to date with the roots. Cancel the calling task to stop; work done so far is kept.
    package func update(progress: (@Sendable (SemanticIndexProgress) -> Void)? = nil) async throws {
        let policy = scope.current
        guard policy.enabled, !policy.roots.isEmpty else { return }
        try Task.checkCancellation()
        await loadIfNeeded()
        try Task.checkCancellation()
        guard !updating else { return }
        updating = true
        defer { updating = false }

        progress?(SemanticIndexProgress(phase: .scanning, indexedFiles: indexedFileCount))
        let scanned = await Self.scan(configuration, policy: policy, scope: scope)
        guard scope.accepts(policy) else { throw CancellationError() }
        try Task.checkCancellation()

        for path in files.keys where scanned.found[path] == nil && !Self.isDatalessOrInsideDataless(path, dataless: scanned.dataless) {
            remove(path)
        }
        let todo = scanned.found.filter { path, stamp in
            guard let existing = files[path] else { return true }
            return existing.size != stamp.size || existing.modified != stamp.modified
        }
        // Newest first: recently touched documents are the likeliest searches.
        .sorted { $0.value.modified > $1.value.modified }

        var report = SemanticIndexProgress(phase: .indexing, total: todo.count, indexedFiles: indexedFileCount)
        do {
            for (index, (path, stamp)) in todo.enumerated() {
                try Task.checkCancellation()
                guard scope.accepts(policy) else { throw CancellationError() }
                let url = URL(fileURLWithPath: path)
                report.processed = index
                report.current = url
                report.indexedFiles = indexedFileCount
                progress?(report)

                let record = await Self.process(url, stamp: stamp, configuration: configuration, embedder: indexEmbedder)
                try Task.checkCancellation()
                guard scope.accepts(policy) else { throw CancellationError() }
                if let record { store(record, at: path) }
                if now() - lastSave >= Self.checkpointInterval { await save() }
                try await throttle()
            }
        } catch {
            // Keep what was finished, on disk too.
            await save()
            throw error
        }
        if !unsavedPaths.isEmpty {
            progress?(SemanticIndexProgress(phase: .saving, processed: todo.count, total: todo.count, indexedFiles: indexedFileCount))
            await save()
        }
        progress?(SemanticIndexProgress(phase: .done, processed: todo.count, total: todo.count, indexedFiles: indexedFileCount))
    }

    /// Rechecks the same ancestors and file eligibility as enumeration before reading a single result.
    package func refresh(_ url: URL) async {
        let policy = scope.current
        let path = PathSpelling.short(url)
        guard !Task.isCancelled, let root = policy.root(for: path), path != root.path else { return }
        await loadIfNeeded()
        guard !Task.isCancelled, scope.accepts(policy) else { return }
        let candidate = URL(filePath: path, directoryHint: .notDirectory)
        let decision = await Self.refreshCandidate(candidate, root: root, configuration: configuration)
        guard !Task.isCancelled, scope.accepts(policy) else { return }
        switch decision {
        case .skip, .skipDirectory, .directory: remove(path)
        case .dataless: return
        case .file(let stamp):
            guard files[path] != nil || files.count < configuration.maxFiles else { return }
            let record = await Self.process(candidate, stamp: stamp, configuration: configuration, embedder: indexEmbedder)
            guard !Task.isCancelled, scope.accepts(policy) else { return }
            if let record, files[path] != nil || files.count < configuration.maxFiles { store(record, at: path) }
        }
    }

    /// Forgets a file (deleted or moved out of the roots).
    package func forget(_ url: URL) {
        remove(url.lexicallyStandardized.path)
    }

    /// Deletes everything stored on disk and in memory.
    package func reset() {
        files = [:]
        indexedFileCount = 0
        wordRows.removeAll()
        sentenceRows.removeAll()
        rowCount = 0
        freeRows = []
        unsavedPaths = []
        saved = nil
        loaded = true
        try? FileManager.default.removeItem(at: storeURL)
        removeChanges()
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

    private func store(_ record: IndexedFile.Pending, at path: String) {
        remove(path)
        var chunks: [IndexedFile.Chunk] = []
        for chunk in record.chunks {
            let row = allocateRow()
            wordRows.set(row, chunk.word)
            sentenceRows.set(row, chunk.sentence)
            chunks.append(IndexedFile.Chunk(text: chunk.text, start: chunk.start, pages: chunk.pages, terms: chunk.terms,
                                            counts: chunk.counts, length: chunk.length, row: row))
        }
        files[path] = IndexedFile(size: record.stamp.size, modified: record.stamp.modified, title: record.title, chunks: chunks)
        if !chunks.isEmpty { indexedFileCount += 1 }
        unsavedPaths.insert(path)
    }

    private func remove(_ path: String) {
        guard let file = files.removeValue(forKey: path) else { return }
        if !file.chunks.isEmpty { indexedFileCount -= 1 }
        for chunk in file.chunks {
            wordRows.set(chunk.row, nil)
            sentenceRows.set(chunk.row, nil)
            freeRows.append(chunk.row)
        }
        unsavedPaths.insert(path)
    }

    private func allocateRow() -> Int {
        if let row = freeRows.popLast() { return row }
        rowCount += 1
        wordRows.grow(to: rowCount)
        sentenceRows.grow(to: rowCount)
        return rowCount - 1
    }

    // MARK: - Search

    /// Documents whose content best matches `text`, best first.
    package func search(_ text: String, in folder: URL? = nil, limit: Int = 20) async -> [SemanticHit] {
        let policy = scope.current
        guard !Task.isCancelled, policy.enabled else { return [] }
        await loadIfNeeded()
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !Task.isCancelled, !query.isEmpty, !files.isEmpty, limit > 0,
              let signals = await signals(for: query, in: folder.map(PathSpelling.short), policy: policy) else { return [] }

        var ranked: [(path: String, score: Float, semantic: Float, keyword: Float)] = []
        for candidate in signals.candidates {
            guard !Task.isCancelled else { return [] }
            let semantic = signals.semantic(word: candidate.word, sentence: candidate.sentence)
            // Some shared words, or clearly closer in meaning than the rest of the collection.
            let relevant = candidate.keyword >= 0.12 || candidate.name > 0 || signals.isClearlyRelated(word: candidate.word)
            let score = Self.blend(semantic: semantic, keyword: candidate.keyword, nameBonus: candidate.name)
            if relevant, score >= configuration.minimumScore { ranked.append((candidate.path, score, semantic, candidate.keyword)) }
        }
        ranked.sort { $0.score > $1.score }

        var hits: [SemanticHit] = []
        for match in ranked.prefix(limit) {
            guard !Task.isCancelled else { return [] }
            guard !match.path.isEmpty,
                  let file = files[match.path],
                  // The passage to quote: best blend of meaning and wording within this document.
                  let chunk = file.chunks.max(by: { signals.chunkScore($0) < signals.chunkScore($1) }) else { continue }
            let snippet = await Self.snippet(chunk.text, chunkStart: chunk.start, pages: chunk.pages, terms: Set(signals.terms),
                                             queryVector: signals.queryWordVector, embedder: queryEmbedder)
            guard !Task.isCancelled else { return [] }
            hits.append(SemanticHit(url: URL(fileURLWithPath: match.path), title: file.title, score: match.score,
                                    snippet: snippet.text, highlights: snippet.highlights, page: snippet.page,
                                    semanticScore: match.semantic, keywordScore: match.keyword))
        }
        return scope.accepts(policy) ? hits : []
    }

    /// Diagnostics: the raw signals behind a search, per document (best passage cosines, keyword score, name overlap).
    package func explain(_ text: String) async -> [(url: URL, word: Float, sentence: Float, keyword: Float, name: Float)] {
        guard !Task.isCancelled else { return [] }
        await loadIfNeeded()
        guard !Task.isCancelled, let signals = await signals(for: text, in: nil, policy: scope.current) else { return [] }
        return signals.candidates.compactMap {
            guard !$0.path.isEmpty else { return nil }
            return (URL(fileURLWithPath: $0.path), $0.word, $0.sentence, $0.keyword, $0.name)
        }
    }

    private func signals(for query: String, in folder: String?, policy: ContentIndexScope.Snapshot) async -> QuerySignals? {
        guard !Task.isCancelled else { return nil }
        let terms = Array(Set(Terms.normalize(query)))
        let embedding = await queryEmbedder.embed([query]).first ?? PassageEmbedding()
        guard !Task.isCancelled else { return nil }
        let wordCosines = embedding.word.map { wordRows.similarities(to: $0, rows: rowCount) } ?? []
        let sentenceCosines = embedding.sentence.map { sentenceRows.similarities(to: $0, rows: rowCount) } ?? []
        guard !Task.isCancelled else { return nil }
        let eligible = files.filter { path, file in
            !file.chunks.isEmpty && policy.root(for: path) != nil
                && (folder.map { ContentIndexScope.Snapshot.contains(path, in: $0) } ?? true)
        }
        let keyword = KeywordScorer(terms: terms, files: eligible)
        var candidates: [QuerySignals.Candidate] = []
        for (path, file) in eligible {
            guard !Task.isCancelled else { return nil }
            let name = keyword.nameOverlap(URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent, title: file.title)
            candidates.append(.init(path: path, word: file.chunks.map { wordCosines[safe: $0.row] }.max() ?? 0,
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
                                         scope: ContentIndexScope) async -> (found: [String: FileStamp], dataless: Set<String>) {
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

    private var storeURL: URL { configuration.storeDirectory.appending(path: "index.sealed") }

    private func loadIfNeeded() async {
        guard !loaded else { return }
        if loading {
            await loadWaiters.waitForRelease()
            return
        }
        loading = true
        defer {
            loading = false
            loaded = true
            loadWaiters.release()
        }
        // Earlier builds kept passages in a plain property list: start over rather than keep that copy around.
        SecureStorage.removeLegacy(configuration.storeDirectory.appending(path: "index.plist"))
        guard let stored: StoredIndex = await Self.read(storeURL, storage: configuration.storage),
              stored.version == StoredIndex.currentVersion,
              stored.revision == Embedder.revision, stored.sentences == configuration.sentenceEmbeddings else { return }
        stored.files.forEach(restore)
        if let id = stored.id {
            var saved = SavedIndex(id: id, size: size(of: files.keys))
            await loadChanges(since: &saved)
            self.saved = saved
        }
        unsavedPaths = []
    }

    private func loadChanges(since saved: inout SavedIndex) async {
        while saved.changes < SavedIndex.maxChanges {
            let url = changesURL(saved.changes)
            guard FileManager.default.fileExists(atPath: url.path) else { return }
            guard let changes: StoredChanges = await Self.read(url, storage: configuration.storage), changes.index == saved.id else {
                // Damaged, or left from an earlier index: the next save writes a whole one and removes these.
                saved.changes = SavedIndex.maxChanges
                return
            }
            changes.removed.forEach(remove)
            changes.files.forEach(restore)
            saved.add(size: changes.removed.count + size(of: changes.files.map(\.path)))
        }
    }

    private func restore(_ file: StoredIndex.File) {
        guard !file.path.isEmpty else { return }
        let context = file.title ?? URL(fileURLWithPath: file.path).deletingPathExtension().lastPathComponent
        let contextLength = context.utf16.count
        guard file.size >= 0, file.modified.isFinite,
              file.chunks.allSatisfy({ $0.isValid(contextLength: contextLength) }) else { return }
        let path = PathSpelling.short(file.path)
        if files[path] != nil { remove(path) }
        var chunks: [IndexedFile.Chunk] = []
        for chunk in file.chunks {
            let row = allocateRow()
            wordRows.set(row, chunk.word.halves())
            sentenceRows.set(row, chunk.sentence.halves())
            chunks.append(IndexedFile.Chunk(text: chunk.text, start: chunk.start, pages: PageMark.unpack(chunk.pages),
                                            terms: chunk.terms.unpacked(), counts: [UInt8](chunk.counts), length: chunk.length,
                                            row: row))
        }
        files[path] = IndexedFile(size: file.size, modified: file.modified, title: file.title, chunks: chunks)
        if !chunks.isEmpty { indexedFileCount += 1 }
    }

    /// Saves what changed beside the index, or the whole index once the changes are as large as it is. A long
    /// rebuild then writes a few times the index's size in all instead of all of it at every save.
    package func save() async {
        guard !unsavedPaths.isEmpty else { return }
        let paths = unsavedPaths
        unsavedPaths = []
        do {
            if let saved, saved.hasRoom(for: size(of: paths)) {
                try await saveChanges(paths, to: saved)
            } else {
                try await saveWhole()
            }
        } catch {
            unsavedPaths.formUnion(paths)
            log.error("Could not save content index: \(error.localizedDescription)")
        }
        // A slow or failed write also gets a full interval before the next automatic checkpoint.
        lastSave = now()
    }

    private func saveChanges(_ paths: Set<String>, to index: SavedIndex) async throws {
        var index = index
        index.add(size: size(of: paths))
        let changes = StoredChanges(index: index.id, removed: paths.filter { files[$0] == nil }, files: paths.compactMap(stored))
        try await Self.write(changes, to: changesURL(index.changes - 1), storage: configuration.storage)
        saved = index
    }

    private func saveWhole() async throws {
        let index = SavedIndex(id: UUID(), size: size(of: files.keys))
        let whole = StoredIndex(id: index.id, sentences: configuration.sentenceEmbeddings, files: files.keys.compactMap(stored))
        try await Self.write(whole, to: storeURL, storage: configuration.storage)
        removeChanges()
        saved = index
    }

    private func stored(_ path: String) -> StoredIndex.File? {
        guard let file = files[path] else { return nil }
        let chunks = file.chunks.map { chunk in
            StoredIndex.Chunk(text: chunk.text, start: chunk.start, pages: PageMark.pack(chunk.pages), terms: .packed(chunk.terms),
                              counts: Data(chunk.counts), length: chunk.length, word: wordRows.data(chunk.row),
                              sentence: sentenceRows.data(chunk.row))
        }
        return .init(path: path, size: file.size, modified: file.modified, title: file.title, chunks: chunks)
    }

    /// How much saving `paths` writes, counted in records: one for each path and one for each of its passages.
    private func size(of paths: some Sequence<String>) -> Int {
        paths.reduce(0) { $0 + 1 + (files[$1]?.chunks.count ?? 0) }
    }

    private func changesURL(_ number: Int) -> URL {
        configuration.storeDirectory.appending(path: "index-changes-\(number).sealed")
    }

    private func removeChanges() {
        for number in 0..<SavedIndex.maxChanges { unlink(changesURL(number).path) }
    }

    @concurrent
    private static func read<Stored: Decodable & Sendable>(_ url: URL, storage: SecureStorage.Context) async -> Stored? {
        guard let data = storage.read(url) else { return nil }
        return try? PropertyListDecoder().decode(Stored.self, from: data)
    }

    @concurrent
    private static func write(_ stored: some Encodable & Sendable, to url: URL, storage: SecureStorage.Context) async throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(stored)
        storage.makeFolder(url.deletingLastPathComponent())
        try storage.write(data, to: url)
    }
}

// MARK: - Storage types

package nonisolated struct FileStamp: Sendable, Hashable {
    package var size: Int64
    package var modified: Double

    package init(size: Int64, modified: Double) {
        self.size = size
        self.modified = modified
    }

    package init?(_ values: URLResourceValues) {
        guard let date = values.contentModificationDate else { return nil }
        size = Int64(values.fileSize ?? 0)
        modified = date.timeIntervalSinceReferenceDate
    }
}

/// A PDF page starting at a UTF-16 offset of a passage.
package nonisolated struct PageMark: Sendable, Hashable {
    package var offset: UInt32
    package var page: UInt32

    package static func pack(_ marks: [PageMark]) -> Data {
        .packed(marks.flatMap { [$0.offset, $0.page] })
    }

    package static func unpack(_ data: Data) -> [PageMark] {
        let values = data.unpacked()
        return stride(from: 0, to: values.count - 1, by: 2).map { PageMark(offset: values[$0], page: values[$0 + 1]) }
    }
}

private nonisolated struct IndexedFile: Sendable {
    struct Chunk: Sendable {
        let text: String
        let start: Int
        /// Where PDF pages begin within `text`.
        let pages: [PageMark]
        /// Sorted term hashes, with matching counts.
        let terms: [UInt32]
        let counts: [UInt8]
        let length: Int
        let row: Int

        func count(of term: UInt32) -> Int {
            var low = 0, high = terms.count - 1
            while low <= high {
                let mid = (low + high) / 2
                if terms[mid] == term { return Int(counts[mid]) }
                if terms[mid] < term { low = mid + 1 } else { high = mid - 1 }
            }
            return 0
        }
    }

    /// A processed file on its way into the index.
    struct Pending: Sendable {
        struct Chunk: Sendable {
            let text: String
            let start: Int
            let pages: [PageMark]
            let terms: [UInt32]
            let counts: [UInt8]
            let length: Int
            let word: [UInt16]?
            let sentence: [UInt16]?
        }

        let stamp: FileStamp
        let title: String?
        let chunks: [Chunk]
    }

    let size: Int64
    let modified: Double
    let title: String?
    let chunks: [Chunk]
}

private nonisolated struct StoredIndex: Codable, Sendable {
    static let currentVersion = 3

    struct Chunk: Codable, Sendable {
        var text: String
        var start: Int
        var pages: Data
        var terms: Data
        var counts: Data
        var length: Int
        /// Float16 bit patterns; empty when the passage had no vector.
        var word: Data
        var sentence: Data

        func isValid(contextLength: Int) -> Bool {
            let textLength = text.utf16.count
            // Keyword length includes the title or filename added by process, not just the passage text.
            let (maximumLength, overflow) = textLength.addingReportingOverflow(contextLength)
            guard !overflow, start >= 0, start <= Int.max - textLength, length >= 0, length <= maximumLength,
                  terms.count % 4 == 0, terms.count / 4 == counts.count, pages.count % 8 == 0 else { return false }
            let hashes = terms.unpacked()
            guard zip(hashes, hashes.dropFirst()).allSatisfy({ $0 < $1 }),
                  counts.allSatisfy({ $0 > 0 }), counts.reduce(0, { $0 + Int($1) }) <= length else { return false }
            let marks = PageMark.unpack(pages)
            guard marks.allSatisfy({ $0.offset <= textLength && $0.page > 0 }),
                  zip(marks, marks.dropFirst()).allSatisfy({ $0.offset <= $1.offset }) else { return false }
            func validVector(_ data: Data, dimension: Int) -> Bool {
                guard !data.isEmpty else { return true }
                guard data.count == dimension * 2 else { return false }
                return data.halves()?.allSatisfy { $0 & 0x7c00 != 0x7c00 } == true
            }
            return validVector(word, dimension: Embedder.wordDimension)
                && validVector(sentence, dimension: Embedder.sentenceDimension)
        }
    }

    struct File: Codable, Sendable {
        var path: String
        var size: Int64
        var modified: Double
        var title: String?
        var chunks: [Chunk]
    }

    var version = currentVersion
    var revision = Embedder.revision
    /// Which index the changes beside it belong to; earlier versions of Strata saved none.
    var id: UUID?
    var sentences: Bool
    var files: [File]
}

/// What changed since the index `index`, or since the changes saved before these.
private nonisolated struct StoredChanges: Codable, Sendable {
    var index: UUID
    var removed: [String]
    var files: [StoredIndex.File]
}

/// The whole index as last saved, and how much is saved beside it.
private nonisolated struct SavedIndex {
    /// Over eight hours of saves every 30 seconds, and still quick to read back at launch.
    static let maxChanges = 1000
    let id: UUID
    let size: Int
    var changes = 0
    private var changesSize = 0

    init(id: UUID, size: Int) {
        self.id = id
        self.size = size
    }

    func hasRoom(for more: Int) -> Bool { changes < Self.maxChanges && changesSize + more < size }

    mutating func add(size: Int) {
        changes += 1
        changesSize += size
    }
}

private nonisolated extension Data {
    static func packed(_ values: [UInt32]) -> Data {
        values.map(\.littleEndian).withUnsafeBytes { Data($0) }
    }

    func unpacked() -> [UInt32] {
        withUnsafeBytes { raw in
            (0..<(raw.count / 4)).map { UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self)) }
        }
    }

    func halves() -> [UInt16]? {
        isEmpty ? nil : withUnsafeBytes { raw in
            (0..<(raw.count / 2)).map { raw.loadUnaligned(fromByteOffset: $0 * 2, as: UInt16.self) }
        }
    }
}

private nonisolated extension Array where Element == Float {
    subscript(safe index: Int) -> Float { indices.contains(index) ? self[index] : 0 }
}

/// Fixed-width Float16 vectors by row, with blocked cosine similarity against a unit-length query.
private nonisolated struct VectorRows {
    let dimension: Int
    private(set) var halves: [UInt16] = []

    init(dimension: Int) { self.dimension = dimension }

    var storageBytes: Int { halves.capacity * MemoryLayout<UInt16>.stride }

    mutating func grow(to rows: Int) {
        if halves.count < rows * dimension { halves.append(contentsOf: repeatElement(0, count: rows * dimension - halves.count)) }
    }

    mutating func removeAll() { halves = [] }

    /// Stores a row; nil zeroes it (scores 0 against everything).
    mutating func set(_ row: Int, _ vector: [UInt16]?) {
        let base = row * dimension
        guard base + dimension <= halves.count else { return }
        if let vector, vector.count == dimension {
            halves.replaceSubrange(base..<base + dimension, with: vector)
        } else {
            halves.replaceSubrange(base..<base + dimension, with: repeatElement(0, count: dimension))
        }
    }

    func data(_ row: Int) -> Data {
        let base = row * dimension
        let slice = halves[base..<base + dimension]
        return slice.allSatisfy { $0 == 0 } ? Data() : slice.withUnsafeBytes { Data($0) }
    }

    func similarities(to query: [Float], rows: Int) -> [Float] {
        guard rows > 0, query.count == dimension, halves.count >= rows * dimension else { return [] }
        var result = [Float](repeating: 0, count: rows)
        let blockRows = 512
        var block = [Float](repeating: 0, count: blockRows * dimension)
        halves.withUnsafeBufferPointer { halves in
            query.withUnsafeBufferPointer { q in
                result.withUnsafeMutableBufferPointer { out in
                    var start = 0
                    while start < rows {
                        if Task.isCancelled { return }
                        let count = min(blockRows, rows - start)
                        block.withUnsafeMutableBufferPointer { floats in
                            Half.decode(UnsafeBufferPointer(rebasing: halves[(start * dimension)..<((start + count) * dimension)]),
                                        into: floats.baseAddress!)
                            vDSP_mmul(floats.baseAddress!, 1, q.baseAddress!, 1, out.baseAddress! + start, 1,
                                      vDSP_Length(count), 1, vDSP_Length(dimension))
                        }
                        start += count
                    }
                }
            }
        }
        return result
    }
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
