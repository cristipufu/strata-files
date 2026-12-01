import Foundation

/// A contiguous search column. Persisted blocks are dirtied at the subscript that changes them,
/// so every mutation, including sibling links and ancestor totals, participates in the next commit.
nonisolated package struct IndexColumn<Element: FixedWidthInteger & Sendable>: RandomAccessCollection,
    Equatable, ExpressibleByArrayLiteral, Sendable {
    private var values: ContiguousArray<Element>
    private var savedCount = 0
    private var modified = Set<Int>()
    // The v9 storage format assigns 16 KiB to each block; its size is part of the on-disk layout.
    static var blockCapacity: Int { (16 * 1024) / MemoryLayout<Element>.stride }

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

    package subscript(index: Int) -> Element {
        get { values[index] }
        set {
            if index < savedCount, newValue != values[index] { modified.insert(index / Self.blockCapacity) }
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
        modified.removeAll(keepingCapacity: true)
    }

    func writeBlocks(all: Bool, _ write: (Int, UnsafeRawBufferPointer) throws -> Void) rethrows {
        let capacity = Self.blockCapacity
        let first = all ? 0 : savedCount / capacity
        try values.withUnsafeBufferPointer { buffer in
            func block(_ number: Int) throws {
                let start = number * capacity
                let range = start..<Swift.min(buffer.count, start + capacity)
                try write(number, UnsafeRawBufferPointer(UnsafeBufferPointer(rebasing: buffer[range])))
            }
            if !all {
                for number in modified where count == savedCount || number < first { try block(number) }
            }
            if all || count > savedCount {
                for number in first..<blockCount { try block(number) }
            }
        }
    }
}
