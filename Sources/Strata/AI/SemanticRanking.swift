import Foundation
import StrataIndex

/// Query statistics and vector scores are valid only for this set of rows. Return
/// document-local passage numbers before a wider search can repack the corpus.
nonisolated struct SemanticRanking {
    struct Winner {
        let candidate: Candidate
        let score: Float
        let semantic: Float
        let position: Int
    }

    struct Selection {
        let winners: [Winner]
        let terms: Set<String>
        let queryWordVector: [Float]?
    }

    struct Candidate {
        let path: String
        let revision: UUID
        let word: Float
        let sentence: Float
        let keyword: Float
        let name: Float
    }

    private let terms: [String]
    private let queryWordVector: [Float]?
    let candidates: [Candidate]
    private let wordCosines: [Float]
    private let sentenceCosines: [Float]
    private let keyword: KeywordScorer
    private let wordCalibration: Calibration
    private let sentenceCalibration: Calibration?

    init?(terms: [String], embedding: PassageEmbedding, corpus: borrowing SemanticCorpus,
          folder: String?, policy: ContentIndexScope.Snapshot) {
        let scopedFolder = folder.map(ContentIndexScope.Folder.init)
        let eligible = corpus.files.filter { path, file in
            !file.chunks.isEmpty && scopedFolder?.contains(path) != false && policy.root(for: path) != nil
        }
        guard !Task.isCancelled, !eligible.isEmpty else { return nil }
        let (wordCosines, sentenceCosines) = corpus.similarities(to: embedding, for: eligible)
        guard !Task.isCancelled else { return nil }
        let keyword = KeywordScorer(terms: terms, files: eligible)
        var candidates: [Candidate] = []
        candidates.reserveCapacity(eligible.count)
        for (path, file) in eligible {
            guard !Task.isCancelled else { return nil }
            candidates.append(.init(path: path, revision: file.revision,
                                    word: file.chunks.lazy.map { wordCosines[safe: $0.row] }.max() ?? 0,
                                    sentence: file.chunks.lazy.map { sentenceCosines[safe: $0.row] }.max() ?? 0,
                                    keyword: file.chunks.lazy.map(keyword.score).max() ?? 0,
                                    name: keyword.nameOverlap(file.nameTerms)))
        }
        self.terms = terms
        queryWordVector = embedding.word
        self.candidates = candidates
        self.wordCosines = wordCosines
        self.sentenceCosines = sentenceCosines
        self.keyword = keyword
        wordCalibration = Calibration(candidates.map(\.word), prior: Calibration.wordPrior, minimumSpread: Calibration.wordSpread)
        sentenceCalibration = sentenceCosines.isEmpty ? nil
            : Calibration(candidates.map(\.sentence), prior: Calibration.sentencePrior, minimumSpread: Calibration.sentenceSpread)
    }

    func select(in corpus: borrowing SemanticCorpus, limit: Int, minimumScore: Float) -> Selection? {
        var ranked = RankedCandidates<Float, Float>(limit: limit)
        for (index, candidate) in candidates.enumerated() {
            guard !Task.isCancelled else { return nil }
            guard candidate.keyword >= 0.12 || candidate.name > 0 || isClearlyRelated(word: candidate.word) else { continue }
            let meaning = semantic(word: candidate.word, sentence: candidate.sentence)
            let score = Self.blend(semantic: meaning, keyword: candidate.keyword, nameBonus: candidate.name)
            if score >= minimumScore, let id = Int32(exactly: index) {
                ranked.add(id: id, score: score, value: meaning)
            }
        }
        let winners = ranked.best().compactMap { entry -> Winner? in
            let candidate = candidates[Int(entry.id)]
            guard !Task.isCancelled, let file = corpus.files[candidate.path], file.revision == candidate.revision,
                  let position = bestPassage(in: file) else { return nil }
            return Winner(candidate: candidate, score: entry.score, semantic: entry.value, position: position)
        }
        return Selection(winners: winners, terms: Set(terms), queryWordVector: queryWordVector)
    }

    private func semantic(word: Float, sentence: Float) -> Float {
        let fromWords = queryWordVector == nil ? nil : wordCalibration.semantic(word)
        let fromSentences = sentenceCalibration?.semantic(sentence)
        switch (fromWords, fromSentences) {
        case let (w?, s?): return 0.75 * w + 0.25 * s
        case let (w?, nil): return w
        case let (nil, s?): return s
        default: return 0
        }
    }

    private func isClearlyRelated(word: Float) -> Bool {
        queryWordVector != nil && wordCalibration.isClearlyRelated(word)
    }

    private func bestPassage(in file: IndexedFile) -> Int? {
        file.chunks.indices.max { chunkScore(file.chunks[$0]) < chunkScore(file.chunks[$1]) }
    }

    private func chunkScore(_ chunk: IndexedFile.Chunk) -> Float {
        Self.blend(semantic: semantic(word: wordCosines[safe: chunk.row], sentence: sentenceCosines[safe: chunk.row]),
                            keyword: keyword.score(chunk), nameBonus: 0)
    }

    /// Embedding cosines depend on the query (a short query scores low against everything), so each document is measured
    /// against the collection's typical score for this query rather than on an absolute scale.
    private struct Calibration {
        static let wordPrior: Float = 0.45
        static let wordSpread: Float = 0.25
        static let sentencePrior: Float = 0.1
        static let sentenceSpread: Float = 0.25

        let typical: Float
        let spread: Float

        init(_ cosines: [Float], prior: Float, minimumSpread: Float) {
            let sorted = cosines.sorted()
            let median = sorted.isEmpty ? prior : sorted[sorted.count / 2]
            // Small collections give a noisy median; lean on the usual unrelated level until there are enough documents.
            let weight = Float(sorted.count) / Float(sorted.count + 8)
            typical = weight * median + (1 - weight) * prior
            spread = max((sorted.last ?? 0) - typical, minimumSpread)
        }

        func semantic(_ cosine: Float) -> Float { min(1, max(0, (cosine - typical) / spread)) }

        func isClearlyRelated(_ cosine: Float) -> Bool { cosine - typical >= 0.6 * spread }
    }

    private static func blend(semantic: Float, keyword: Float, nameBonus: Float) -> Float {
        min(1, 0.6 * semantic + 0.4 * keyword.squareRoot() + 0.1 * nameBonus)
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
    func nameOverlap(_ nameTerms: Set<String>) -> Float {
        guard !terms.isEmpty else { return 0 }
        return Float(terms.count(where: nameTerms.contains)) / Float(terms.count)
    }
}
