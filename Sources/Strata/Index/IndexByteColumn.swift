/// A nonnegative word holds a byte count directly. Its negative counterpart
/// references one private Int64 slot. The slot stays with its row even if the
/// size later shrinks, until compaction builds a new column from live values.
nonisolated package struct IndexByteColumn: Sendable, Equatable {
    private let compact: Bool
    package private(set) var words = IndexColumn<Int32>()
    package private(set) var wide = IndexColumn<Int64>()

    package var count: Int { compact ? words.count : wide.count }

    init(_ detail: IndexFileDetail) {
        compact = detail == .searchableFiles
    }

    init(flat values: IndexColumn<Int64>) {
        compact = false
        wide = values
    }

    /// The number of negative words determines the size of the second column.
    /// Two rows must never share a mutable value, even if they have the same size.
    init?(words: IndexColumn<Int32>, checkCancellation: () throws -> Void,
          loadWide: (Int) throws -> IndexColumn<Int64>) rethrows {
        guard let count = try Self.slotCount(in: words, checkCancellation: checkCancellation) else { return nil }
        compact = true
        self.words = words
        wide = try loadWide(count)
        guard wide.count == count else { return nil }
    }

    private static func slotCount(in words: IndexColumn<Int32>, checkCancellation: () throws -> Void) rethrows -> Int? {
        var seen = IndexBitSet(capacity: words.count)
        var count = 0, highest = -1
        for row in words.indices {
            if row.isMultiple(of: IndexCompaction.cancellationInterval) { try checkCancellation() }
            let word = words[row]
            guard word < 0 else { continue }
            let index = Int(~word)
            guard index < words.count, seen.insert(index) else { return nil }
            highest = max(index, highest)
            count += 1
        }
        return count == highest + 1 ? count : nil
    }

    mutating func reserveCapacity(_ count: Int) {
        if compact { words.reserveCapacity(count) }
        else { wide.reserveCapacity(count) }
    }

    mutating func append(_ value: Int64) {
        if compact { words.append(encode(value)) }
        else { wide.append(value) }
    }

    private mutating func encode(_ value: Int64) -> Int32 {
        if value >= 0, value <= Int32.max { return Int32(value) }
        let reference = ~Int32(wide.count)
        wide.append(value)
        return reference
    }

    subscript(row: Int) -> Int64 {
        get {
            guard compact else { return wide[row] }
            let word = words[row]
            return word >= 0 ? Int64(word) : wide[Int(~word)]
        }
        set {
            guard compact else { wide[row] = newValue; return }
            let word = words[row]
            if word < 0 { wide[Int(~word)] = newValue }
            else { words[row] = encode(newValue) }
        }
    }

    mutating func didCommit() {
        words.didCommit()
        wide.didCommit()
    }

    struct Values {
        fileprivate let words: UnsafeBufferPointer<Int32>?
        fileprivate let wide: UnsafeBufferPointer<Int64>

        @inline(__always)
        subscript(row: Int) -> Int64 {
            guard let words else { return wide[row] }
            let word = words[row]
            return word >= 0 ? Int64(word) : wide[Int(~word)]
        }
    }

    func withValues<T>(_ body: (Values) throws -> T) rethrows -> T {
        try words.withUnsafeBufferPointer { words in
            try wide.withUnsafeBufferPointer { wide in
                try body(Values(words: compact ? words : nil, wide: wide))
            }
        }
    }
}
