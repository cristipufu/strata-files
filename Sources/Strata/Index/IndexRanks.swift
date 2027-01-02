/// One bit per position, for the temporary sets used to validate saved columns.
nonisolated struct IndexBitSet {
    private static let width = UInt64.bitWidth
    private var words: [UInt64]

    init(capacity: Int) {
        words = Array(repeating: 0, count: (capacity + Self.width - 1) / Self.width)
    }

    mutating func insert(_ index: Int) -> Bool {
        let block = index / Self.width
        let mask = UInt64(1) << (index % Self.width)
        guard words[block] & mask == 0 else { return false }
        words[block] |= mask
        return true
    }

    func contains(_ index: Int) -> Bool {
        words[index / Self.width] & (UInt64(1) << (index % Self.width)) != 0
    }

    /// The caller needs consecutive boundaries. Stop at the requested end even
    /// when a short invalid range precedes a very long name.
    func areConsecutive(_ first: Int, _ last: Int) -> Bool {
        var block = first / Self.width
        let suffix = words[block] >> (first % Self.width)
        guard suffix & 1 != 0 else { return false }
        if suffix > 1 { return first + 1 + (suffix >> 1).trailingZeroBitCount == last }
        while block < last / Self.width {
            block += 1
            let bits = words[block]
            if bits != 0 { return block * Self.width + bits.trailingZeroBitCount == last }
        }
        return false
    }
}

/// One bit per source row and a prefix count per machine word. Both splitting
/// size tables and removing rows need the rank of an entry without a full ID map.
nonisolated struct IndexRanks: Sendable {
    private struct Block: Sendable {
        let before: Int
        var members: UInt64 = 0
    }

    private var blocks: [Block] = []
    private(set) var count = 0
    private(set) var memberCount = 0

    mutating func reserveCapacity(_ entries: Int) {
        blocks.reserveCapacity((entries + UInt64.bitWidth - 1) / UInt64.bitWidth)
    }

    mutating func append(_ member: Bool) {
        let bit = count % UInt64.bitWidth
        if bit == 0 { blocks.append(Block(before: memberCount)) }
        if member {
            blocks[count / UInt64.bitWidth].members |= 1 << bit
            memberCount += 1
        }
        count += 1
    }

    @inline(__always)
    func contains(_ index: Int) -> Bool {
        blocks[index / UInt64.bitWidth].members & (1 << (index % UInt64.bitWidth)) != 0
    }

    @inline(__always)
    func position(_ index: Int) -> (member: Bool, before: Int) {
        let block = blocks[index / UInt64.bitWidth]
        let bit = UInt64(1) << (index % UInt64.bitWidth)
        let before = block.before + (block.members & (bit - 1)).nonzeroBitCount
        return (block.members & bit != 0, before)
    }
}
