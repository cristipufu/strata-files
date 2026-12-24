import Accelerate
import Foundation

/// Only this value owns passage rows. A checkpoint takes the bytes for a row before it can be recycled.
nonisolated struct SemanticCorpus: Sendable {
    private(set) var files: [String: IndexedFile] = [:]
    /// Passage vectors by row (Float16). Rows of deleted passages are recycled.
    private var wordRows = VectorRows(dimension: Embedder.wordDimension)
    private var sentenceRows: VectorRows
    private var rowCount = 0
    private var freeRows: [Int] = []
    private(set) var indexedFileCount = 0

    init(sentences: Bool) {
        sentenceRows = VectorRows(dimension: sentences ? Embedder.sentenceDimension : 0)
    }

    var vectorStorageBytes: (word: Int, sentence: Int) { (wordRows.storageBytes, sentenceRows.storageBytes) }

    func similarities(to embedding: PassageEmbedding) -> (word: [Float], sentence: [Float]) {
        (embedding.word.map { wordRows.similarities(to: $0, rows: rowCount) } ?? [],
         embedding.sentence.map { sentenceRows.similarities(to: $0, rows: rowCount) } ?? [])
    }

    mutating func store(_ record: IndexedFile.Pending, at path: String) {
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
    }

    @discardableResult
    mutating func remove(_ path: String) -> Bool {
        guard let file = files.removeValue(forKey: path) else { return false }
        if !file.chunks.isEmpty { indexedFileCount -= 1 }
        if indexedFileCount == 0 {
            wordRows.clear()
            sentenceRows.clear()
            freeRows = []
            rowCount = 0
            return true
        }
        for chunk in file.chunks {
            wordRows.set(chunk.row, nil)
            sentenceRows.set(chunk.row, nil)
            freeRows.append(chunk.row)
        }
        return true
    }

    private mutating func allocateRow() -> Int {
        if let row = freeRows.popLast() { return row }
        rowCount += 1
        wordRows.grow(to: rowCount)
        sentenceRows.grow(to: rowCount)
        return rowCount - 1
    }

    func document(at path: String) -> StoredDocument? {
        guard let file = files[path] else { return nil }
        let chunks = file.chunks.map { chunk in
            StoredDocument.Chunk(text: chunk.text, start: chunk.start, pages: PageMark.pack(chunk.pages),
                                 terms: .packed(chunk.terms), counts: Data(chunk.counts), length: chunk.length,
                                 word: wordRows.data(chunk.row), sentence: sentenceRows.data(chunk.row))
        }
        return StoredDocument(path: path, size: file.size, modified: file.modified, title: file.title, chunks: chunks)
    }
}

/// Fixed-width Float16 vectors by row, with blocked cosine similarity against a unit-length query.
private nonisolated struct VectorRows: Sendable {
    let dimension: Int
    private var halves: [UInt16] = []

    init(dimension: Int) { self.dimension = dimension }

    var storageBytes: Int { halves.capacity * MemoryLayout<UInt16>.stride }

    mutating func clear() { halves = [] }

    mutating func grow(to rows: Int) {
        if halves.count < rows * dimension { halves.append(contentsOf: repeatElement(0, count: rows * dimension - halves.count)) }
    }

    /// A missing vector scores zero against every query.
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
        guard rows > 0, dimension > 0, query.count == dimension, halves.count >= rows * dimension else { return [] }
        var result = [Float](repeating: 0, count: rows)
        let blockRows = 512
        var block = [Float](repeating: 0, count: blockRows * dimension)
        halves.withUnsafeBufferPointer { halves in
            query.withUnsafeBufferPointer { q in
                result.withUnsafeMutableBufferPointer { out in
                    guard let query = q.baseAddress, let output = out.baseAddress else { return }
                    var start = 0
                    while start < rows {
                        if Task.isCancelled { return }
                        let count = min(blockRows, rows - start)
                        block.withUnsafeMutableBufferPointer { floats in
                            guard let buffer = floats.baseAddress else { return }
                            Half.decode(UnsafeBufferPointer(rebasing: halves[(start * dimension)..<((start + count) * dimension)]),
                                        into: buffer)
                            vDSP_mmul(buffer, 1, query, 1, output + start, 1,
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
