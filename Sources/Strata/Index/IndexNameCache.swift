/// Names are immutable. Reuse an existing range only for an exact byte match,
/// including case and Unicode normalization. A collision costs one more literal.
/// Row identity, links and metadata always belong to the individual entry.
nonisolated struct IndexNameCache: Sendable {
    private struct Slot: Sendable {
        var offset: UInt32 = 0
        var length: UInt16 = 0
    }

    private static let initialSlots = 256
    private static let maximumSlots = 65_536
    private static let bytesPerSlot = 8
    private var slots: [Slot] = []
    private(set) var reusedBytes: Int

    init(reusedBytes: Int = 0) {
        self.reusedBytes = reusedBytes
    }

    mutating func append(_ name: UnsafeRawBufferPointer, to bytes: inout IndexColumn<UInt8>, sharing: Bool) -> UInt32 {
        let start = UInt32(bytes.count)
        if sharing, let stored = bytes.withUnsafeBufferPointer({ existingOffset(for: name, in: $0) }) {
            return stored
        }
        bytes.append(contentsOf: name)
        return start
    }

    /// On a miss the caller appends the literal at the end of the borrowed pool.
    mutating func existingOffset(for name: UnsafeRawBufferPointer, in bytes: UnsafeBufferPointer<UInt8>) -> UInt32? {
        guard !name.isEmpty else { return nil }
        let index = slot(for: name, byteCount: bytes.count)
        let previous = slots[index]
        let offset = Int(previous.offset)
        if previous.length == name.count, name.elementsEqual(bytes[offset..<(offset + name.count)]) {
            reusedBytes += name.count
            return previous.offset
        }
        slots[index] = Slot(offset: UInt32(bytes.count), length: UInt16(name.count))
        return nil
    }

    private mutating func slot(for name: UnsafeRawBufferPointer, byteCount: Int) -> Int {
        if slots.count < Self.maximumSlots, byteCount >= slots.count * Self.bytesPerSlot {
            let count = max(Self.initialSlots, slots.count * 2)
            slots = Array(repeating: Slot(), count: count)
        }
        var hash = Hasher()
        hash.combine(bytes: name)
        return hash.finalize() & (slots.count - 1)
    }
}

/// A saved range either extends the pool or names one whole previous literal.
/// Validation is independent of the cache size, collisions and hash seed.
nonisolated struct IndexNameLayout {
    private let available: Int
    private var boundaries: IndexBitSet?
    private(set) var byteCount = 0
    private(set) var reusedBytes = 0

    init(_ detail: IndexFileDetail, available: Int) {
        self.available = available
        if detail == .searchableFiles {
            boundaries = IndexBitSet(capacity: available + 1)
            _ = boundaries?.insert(0)
        }
    }

    mutating func accepts(offset: UInt32, length: UInt16) -> Bool {
        let start = Int(offset), end = start + Int(length)
        guard end <= available, byteCount + reusedBytes + Int(length) <= UInt32.max else { return false }
        if start == byteCount {
            byteCount = end
            _ = boundaries?.insert(end)
            return true
        }
        guard length != 0, end <= byteCount, boundaries?.areConsecutive(start, end) == true else { return false }
        reusedBytes += Int(length)
        return true
    }
}
