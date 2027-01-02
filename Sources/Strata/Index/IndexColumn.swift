import Foundation

/// The v9 snapshots and subsequent database formats share the same block size.
nonisolated enum IndexBlockLayout {
    static let byteCapacity = 16 * 1024
}

/// A contiguous search column. Persisted blocks are dirtied at the subscript that changes them,
/// so every mutation, including sibling links and ancestor totals, participates in the next commit.
nonisolated package struct IndexColumn<Element: FixedWidthInteger & Sendable>: RandomAccessCollection,
    Equatable, ExpressibleByArrayLiteral, Sendable {
    private var values: ContiguousArray<Element>
    private var savedCount = 0
    private var modified = IndexSet()
    // The v9 storage format assigns 16 KiB to each block; its size is part of the on-disk layout.
    static var blockCapacity: Int { IndexBlockLayout.byteCapacity / MemoryLayout<Element>.stride }

    var blockCount: Int { (count + Self.blockCapacity - 1) / Self.blockCapacity }

    /// Leave room for the first burst of file events after a cold load.
    static func growthHeadroom(for count: Int) -> Int {
        count < 4096 ? 0 : Swift.min(Swift.max(1024, count / 8), (16 * 1024 * 1024) / MemoryLayout<Element>.stride)
    }

    init(_ values: ContiguousArray<Element> = []) { self.values = values }
    package init(arrayLiteral elements: Element...) { values = ContiguousArray(elements) }
    package var startIndex: Int { 0 }
    package var endIndex: Int { values.count }
    package var count: Int { values.count }

    package subscript(bounds: Range<Int>) -> ArraySlice<Element> { values[bounds] }

    package subscript(index: Int) -> Element {
        get { values[index] }
        set {
            guard values[index] != newValue else { return }
            if index < savedCount { modified.insert(index) }
            values[index] = newValue
        }
    }

    package static func == (lhs: Self, rhs: Self) -> Bool { lhs.values == rhs.values }
    package mutating func reserveCapacity(_ count: Int) { values.reserveCapacity(count) }
    package mutating func append(_ value: Element) { values.append(value) }
    package mutating func append<S: Sequence>(contentsOf elements: S) where S.Element == Element {
        values.append(contentsOf: elements)
    }

    package func withUnsafeBufferPointer<T>(_ body: (UnsafeBufferPointer<Element>) throws -> T) rethrows -> T {
        try values.withUnsafeBufferPointer(body)
    }

    mutating func didCommit() {
        savedCount = count
        modified.removeAll()
    }

    /// Emit final values once, even if an entry changed repeatedly since the last durable checkpoint.
    /// Appends form one contiguous range. Ranges never cross a snapshot block.
    func writeRanges(all: Bool, wholeBlocks: Bool, _ write: (Int, Int, UnsafeRawBufferPointer) throws -> Void) rethrows {
        let capacity = Self.blockCapacity
        try values.withUnsafeBufferPointer { buffer in
            var lastEnd = 0
            func emit(_ range: Range<Int>) throws {
                var start = range.lowerBound
                var end = range.upperBound
                if wholeBlocks {
                    start = Swift.max(lastEnd, start / capacity * capacity)
                    end = Swift.min(count, ((end + capacity - 1) / capacity) * capacity)
                    lastEnd = end
                }
                while start < end {
                    let part = start / capacity
                    let next = Swift.min(end, (part + 1) * capacity)
                    let slice = UnsafeBufferPointer(rebasing: buffer[start..<next])
                    try write(part, (start % capacity) * MemoryLayout<Element>.stride, UnsafeRawBufferPointer(slice))
                    start = next
                }
            }
            if all { try emit(0..<count); return }
            for range in modified.rangeView { try emit(range) }
            if savedCount < count { try emit(savedCount..<count) }
        }
    }
}

/// Clear dirty ranges only after this revision of every column was committed together.
nonisolated extension IndexStore.Storage {
    mutating func clearCommittedBlocks() {
        parent.didCommit()
        firstChild.didCommit()
        nextSibling.didCommit()
        nameStart.didCommit()
        nameLength.didCommit()
        sizes.didCommit()
        mtime.didCommit()
        fileKey.didCommit()
        flags.didCommit()
        names.didCommit()
    }
}
