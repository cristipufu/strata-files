import Foundation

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

/// Text is needed for writing new passages and quoting search results. The ranking data
/// can stay warm without keeping the contents of every document in memory.
nonisolated struct SemanticPassage: Sendable {
    struct Request: Sendable {
        let path: String
        let stamp: FileStamp
        let position: Int
    }

    let text: String
    let start: Int
    let pages: [PageMark]

    init(_ chunk: IndexedFile.Pending.Chunk) {
        text = chunk.text
        start = chunk.start
        pages = chunk.pages
    }
}

nonisolated struct IndexedFile: Sendable {
    // A replacement may have the same size, date and recycled passage rows.
    let revision = UUID()

    struct Chunk: Sendable {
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

    let stamp: FileStamp
    let title: String?
    let nameTerms: Set<String>
    private(set) var chunks: [Chunk]

    init(_ record: Pending, at path: String, chunks: [Chunk]) {
        stamp = record.stamp
        title = record.title
        self.chunks = chunks
        let name = URL(filePath: path, directoryHint: .notDirectory).deletingPathExtension().lastPathComponent
        nameTerms = chunks.isEmpty ? [] : Set(Terms.normalize(name + " " + (title ?? "")))
    }

    func reassigningRows(_ assign: (Int) -> Int) -> IndexedFile {
        var copy = self
        copy.chunks = chunks.map { Chunk(terms: $0.terms, counts: $0.counts, length: $0.length, row: assign($0.row)) }
        return copy
    }
}

nonisolated struct StoredDocument: Encodable, Sendable {
    enum CodingKeys: String, CodingKey { case path, size, modified, title, chunks }

    struct Chunk: Codable, Sendable {
        var text: String
        var start: Int
        var pages: Data
        var terms: Data
        var counts: Data
        var length: Int
        /// Float16 bit patterns, empty when the passage had no vector.
        var word: Data
        var sentence: Data

        func validated(contextLength: Int) -> IndexedFile.Pending.Chunk? {
            let textLength = text.utf16.count
            // Keyword length includes the title or filename added by process, not just the passage text.
            let (maximumLength, overflow) = textLength.addingReportingOverflow(contextLength)
            guard !overflow, start >= 0, start <= Int.max - textLength, length >= 0, length <= maximumLength,
                  terms.count % 4 == 0, terms.count / 4 == counts.count, pages.count % 8 == 0,
                  word.isEmpty || word.count == Embedder.wordDimension * 2,
                  sentence.isEmpty || sentence.count == Embedder.sentenceDimension * 2 else { return nil }
            let hashes = terms.unpacked()
            let frequencies = [UInt8](counts)
            guard zip(hashes, hashes.dropFirst()).allSatisfy({ $0 < $1 }),
                  !frequencies.contains(0), frequencies.reduce(0, { $0 + Int($1) }) <= length else { return nil }
            let marks = PageMark.unpack(pages)
            guard marks.allSatisfy({ $0.offset <= textLength && $0.page > 0 }),
                  zip(marks, marks.dropFirst()).allSatisfy({ $0.offset <= $1.offset }) else { return nil }
            let words = word.halves(), sentences = sentence.halves()
            guard words?.allSatisfy({ Float16(bitPattern: $0).isFinite }) != false,
                  sentences?.allSatisfy({ Float16(bitPattern: $0).isFinite }) != false else { return nil }
            return .init(text: text, start: start, pages: marks, terms: hashes, counts: frequencies,
                         length: length, word: words, sentence: sentences)
        }
    }

    let path: String
    let size: Int64
    let modified: Double
    let title: String?
    let chunks: [Chunk]

    struct Summary: Codable, Sendable {
        let path: String
        let size: Int64
        let modified: Double
        let passages: Int

        func stamp(maxChunks: Int) -> FileStamp? {
            guard path.utf8.first == UInt8(ascii: "/"), !path.utf8.contains(0), path.utf8.count <= Int(PATH_MAX),
                  PathSpelling.short(path) == PathSpelling.short(URL(filePath: path, directoryHint: .notDirectory)),
                  size >= 0, modified.isFinite, passages >= 0, passages <= maxChunks else { return nil }
            return FileStamp(size: size, modified: modified)
        }
    }

    var summary: Summary { Summary(path: path, size: size, modified: modified, passages: chunks.count) }

    func validated() -> IndexedFile.Pending? {
        guard let stamp = summary.stamp(maxChunks: chunks.count) else { return nil }
        let context = title ?? URL(filePath: path, directoryHint: .notDirectory).deletingPathExtension().lastPathComponent
        let contextLength = context.utf16.count
        var passages: [IndexedFile.Pending.Chunk] = []
        passages.reserveCapacity(chunks.count)
        for chunk in chunks {
            guard let passage = chunk.validated(contextLength: contextLength) else { return nil }
            passages.append(passage)
        }
        return .init(stamp: stamp, title: title, chunks: passages)
    }
}

nonisolated extension StoredDocument: DecodableWithConfiguration {
    init(from decoder: Decoder, configuration maxChunks: Int) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        path = try values.decode(String.self, forKey: .path)
        size = try values.decode(Int64.self, forKey: .size)
        modified = try values.decode(Double.self, forKey: .modified)
        title = try values.decodeIfPresent(String.self, forKey: .title)
        var passages = try values.nestedUnkeyedContainer(forKey: .chunks)
        guard let count = passages.count, count <= maxChunks else {
            throw DecodingError.dataCorruptedError(in: passages, debugDescription: "Too many passages")
        }
        var decoded: [Chunk] = []
        decoded.reserveCapacity(count)
        while !passages.isAtEnd { decoded.append(try passages.decode(Chunk.self)) }
        chunks = decoded
    }
}

nonisolated extension Data {
    static func packed(_ values: [UInt32]) -> Data {
        #if _endian(little)
        values.withUnsafeBufferPointer { Data(buffer: $0) }
        #else
        values.map(\.littleEndian).withUnsafeBytes { Data($0) }
        #endif
    }

    func unpacked() -> [UInt32] {
        #if _endian(little)
        integers(UInt32.self)
        #else
        integers(UInt32.self).map(UInt32.init(littleEndian:))
        #endif
    }

    func halves() -> [UInt16]? { isEmpty ? nil : integers(UInt16.self) }

    /// The property list can start a vector on an unaligned byte. Copy into the
    /// final array in one pass without binding that source storage to an integer type.
    private func integers<T: FixedWidthInteger>(_ type: T.Type) -> [T] {
        let length = count / MemoryLayout<T>.stride
        guard length > 0 else { return [] }
        var values = [T](repeating: 0, count: length)
        values.withUnsafeMutableBufferPointer { _ = copyBytes(to: $0) }
        return values
    }
}
