import Accelerate
import Darwin
import Foundation

/// Only this value owns passage rows. A checkpoint takes the bytes for a row before it can be recycled.
nonisolated struct SemanticCorpus: Sendable {
    private(set) var files: [String: IndexedFile] = [:]
    private var passages: [String: [SemanticPassage]] = [:]
    /// Passage vectors by row (Float16). Rows of deleted passages are recycled.
    private var wordRows = VectorRows(dimension: Embedder.wordDimension)
    private var sentenceRows: VectorRows
    private var freeRows: [Int] = []
    private(set) var indexedFileCount = 0

    init(sentences: Bool) {
        sentenceRows = VectorRows(dimension: sentences ? Embedder.sentenceDimension : 0)
    }

    var vectorStorageBytes: (word: Int, sentence: Int) { (wordRows.storageBytes, sentenceRows.storageBytes) }

    func similarities(to embedding: PassageEmbedding, for selection: [String: IndexedFile]? = nil) -> (word: [Float], sentence: [Float]) {
        guard embedding.word != nil || embedding.sentence != nil else { return ([], []) }
        let blocks = selection.flatMap { $0.count < files.count ? wordRows.blocksCovering($0.values) : nil }
        return (embedding.word.map { wordRows.similarities(to: $0, in: blocks) } ?? [],
                embedding.sentence.map { sentenceRows.similarities(to: $0, in: blocks) } ?? [])
    }

    mutating func store(_ record: IndexedFile.Pending, at path: String, retainingText: Bool = true) {
        remove(path)
        var chunks: [IndexedFile.Chunk] = []
        if retainingText { passages[path] = record.chunks.map(SemanticPassage.init) }
        chunks.reserveCapacity(record.chunks.count)
        for chunk in record.chunks {
            let row = storeRow(word: chunk.word, sentence: chunk.sentence)
            chunks.append(.init(terms: chunk.terms, counts: chunk.counts, length: chunk.length, row: row))
        }
        files[path] = IndexedFile(record, at: path, chunks: chunks)
        if !chunks.isEmpty { indexedFileCount += 1 }
    }

    @discardableResult
    mutating func remove(_ path: String) -> Bool {
        guard let file = files.removeValue(forKey: path) else { return false }
        passages.removeValue(forKey: path)
        if !file.chunks.isEmpty { indexedFileCount -= 1 }
        if indexedFileCount == 0 {
            wordRows.clear()
            sentenceRows.clear()
            freeRows = []
            return true
        }
        for chunk in file.chunks {
            wordRows.set(chunk.row, nil)
            sentenceRows.set(chunk.row, nil)
            freeRows.append(chunk.row)
        }
        return true
    }

    private mutating func storeRow(word: [UInt16]?, sentence: [UInt16]?) -> Int {
        let row = freeRows.popLast() ?? wordRows.count
        wordRows.set(row, word)
        sentenceRows.set(row, sentence)
        return row
    }

    mutating func releaseText() { passages = [:] }

    /// A row belongs to its corpus. A document keeps its revision and passage order when
    /// promoted from a scoped search, or kept through a cache release.
    mutating func copy(_ file: IndexedFile, at path: String, from source: SemanticCorpus) {
        remove(path)
        passages[path] = source.passages[path]
        let copy = file.reassigningRows { row in
            storeRow(word: source.wordRows.vector(row), sentence: source.sentenceRows.vector(row))
        }
        files[path] = copy
        if !copy.chunks.isEmpty { indexedFileCount += 1 }
    }

    func retaining(_ paths: Set<String>) -> SemanticCorpus? {
        var kept = SemanticCorpus(sentences: sentenceRows.dimension > 0)
        for path in paths {
            guard let file = files[path], passages[path]?.count == file.chunks.count else { return nil }
            kept.copy(file, at: path, from: self)
        }
        return kept
    }

    func passage(at path: String, position: Int) -> SemanticPassage? {
        guard let text = passages[path], text.indices.contains(position) else { return nil }
        return text[position]
    }

    func document(at path: String) -> StoredDocument? {
        guard let file = files[path], let text = passages[path], file.chunks.count == text.count else { return nil }
        let chunks = zip(file.chunks, text).map { chunk, passage in
            StoredDocument.Chunk(text: passage.text, start: passage.start, pages: PageMark.pack(passage.pages),
                                 terms: .packed(chunk.terms), counts: Data(chunk.counts), length: chunk.length,
                                 word: wordRows.data(chunk.row), sentence: sentenceRows.data(chunk.row))
        }
        return StoredDocument(path: path, size: file.stamp.size, modified: file.stamp.modified, title: file.title, chunks: chunks)
    }
}

/// A corpus owns its vector rows in the same blocks used for cosine scoring. Growing or
/// editing a shared corpus never copies the entire set of vectors.
private nonisolated struct VectorRows: Sendable {
    private static let rowsPerBlock = 512
    let dimension: Int
    private let rowBytes: Int
    private var blocks: [Data] = []
    private(set) var count = 0

    init(dimension: Int) {
        self.dimension = dimension
        rowBytes = dimension * MemoryLayout<UInt16>.stride
    }

    var storageBytes: Int { blocks.reduce(0) { $0 + $1.count } }

    mutating func clear() {
        blocks = []
        count = 0
    }

    /// The allocator can keep hundreds of megabytes of freed blocks charged to the app.
    /// Data owns these anonymous pages and unmaps them when the last snapshot lets go.
    private static func makeBlock(bytes: Int) -> Data {
        guard let address = mmap(nil, bytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0),
              address != MAP_FAILED else { return Data(count: bytes) }
        return Data(bytesNoCopy: address, count: bytes, deallocator: .unmap)
    }

    /// A passage can have keywords but no embedding. Keep its row number and
    /// leave a block unallocated until it receives a vector.
    mutating func set(_ row: Int, _ vector: [UInt16]?) {
        guard dimension > 0 else { return }
        let block = row / Self.rowsPerBlock
        count = max(count, row + 1)
        if block == blocks.count { blocks.append(Data()) }
        let start = (row % Self.rowsPerBlock) * rowBytes
        let end = start + rowBytes
        if blocks[block].count < end {
            guard vector?.count == dimension else { return }
            if block == 0 { blocks[block].count = end }
            else { blocks[block] = Self.makeBlock(bytes: Self.rowsPerBlock * rowBytes) }
        }
        blocks[block].withUnsafeMutableBytes { raw in
            let bytes = UnsafeMutableRawBufferPointer(rebasing: raw[start..<end])
            if let vector, vector.count == dimension {
                vector.withUnsafeBytes { bytes.copyMemory(from: $0) }
            } else {
                bytes.initializeMemory(as: UInt8.self, repeating: 0)
            }
        }
    }

    private func withVector<T>(_ row: Int, _ read: (UnsafeBufferPointer<UInt16>) -> T) -> T? {
        guard dimension > 0 else { return nil }
        let start = (row % Self.rowsPerBlock) * dimension
        return blocks[row / Self.rowsPerBlock].withUnsafeBytes { bytes in
            guard bytes.count >= (start + dimension) * MemoryLayout<UInt16>.stride else { return nil }
            let values = bytes.bindMemory(to: UInt16.self)
            let slice = UnsafeBufferPointer(rebasing: values[start..<(start + dimension)])
            return slice.allSatisfy { $0 == 0 } ? nil : read(slice)
        }
    }

    func data(_ row: Int) -> Data { withVector(row) { Data(buffer: $0) } ?? Data() }
    func vector(_ row: Int) -> [UInt16]? { withVector(row, Array.init) }

    /// A previous, wider query may have loaded the whole library. Keep row numbers
    /// stable for snippets while skipping blocks outside this folder.
    func blocksCovering(_ files: Dictionary<String, IndexedFile>.Values) -> Set<Int>? {
        guard blocks.count > 1 else { return nil }
        var needed: Set<Int> = []
        for file in files {
            if Task.isCancelled { return [] }
            for chunk in file.chunks { needed.insert(chunk.row / Self.rowsPerBlock) }
            if needed.count == blocks.count { return nil }
        }
        return needed
    }

    func similarities(to query: [Float], in selection: Set<Int>?) -> [Float] {
        let rows = count
        guard dimension > 0, query.count == dimension, rows > 0 else { return [] }
        var result = [Float](repeating: 0, count: rows)
        var scratch = [Float](repeating: 0, count: min(rows, Self.rowsPerBlock) * dimension)
        query.withUnsafeBufferPointer { query in
            result.withUnsafeMutableBufferPointer { output in
                scratch.withUnsafeMutableBufferPointer { floats in
                    guard let query = query.baseAddress, let output = output.baseAddress, let buffer = floats.baseAddress else { return }
                    for (index, block) in blocks.enumerated() {
                        if Task.isCancelled { return }
                        if let selection, !selection.contains(index) { continue }
                        let start = index * Self.rowsPerBlock
                        let count = min(rows - start, block.count / rowBytes)
                        guard count > 0 else { continue }
                        block.withUnsafeBytes { raw in
                            let prefix = raw.bindMemory(to: UInt16.self).prefix(count * dimension)
                            Half.decode(UnsafeBufferPointer(rebasing: prefix), into: buffer)
                        }
                        vDSP_mmul(buffer, 1, query, 1, output + start, 1, vDSP_Length(count), 1, vDSP_Length(dimension))
                    }
                }
            }
        }
        return result
    }
}
