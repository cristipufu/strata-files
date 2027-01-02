import StrataSupport

private nonisolated extension IndexRanks {
    @inline(__always)
    func sizePosition(_ index: Int) -> IndexSizes.Position {
        let rank = position(index)
        return rank.member ? .total(rank.before) : .file(index - rank.before)
    }
}

/// A folder has one complete total, regardless of how many of its files are searchable.
/// The flat import format uses the same three columns for all entries until conversion.
nonisolated package struct IndexFolderTotals: Sendable {
    package var bytes: IndexByteColumn
    package var allocated: IndexByteColumn
    package var files = IndexColumn<UInt32>()

    init(_ detail: IndexFileDetail) {
        bytes = IndexByteColumn(detail)
        allocated = IndexByteColumn(detail)
    }

    mutating func reserveCapacity(_ count: Int) {
        bytes.reserveCapacity(count)
        allocated.reserveCapacity(count)
        files.reserveCapacity(count)
    }

    mutating func didCommit() {
        bytes.didCommit()
        allocated.didCommit()
        files.didCommit()
    }
}

/// File sizes support size filters, duplicate detection and incremental folder updates.
/// A file always contributes one item. Files omitted from search have no slot here.
nonisolated package struct IndexFileSizes: Sendable {
    package var bytes: IndexByteColumn
    package var allocated: IndexByteColumn

    init(_ detail: IndexFileDetail) {
        bytes = IndexByteColumn(detail)
        allocated = IndexByteColumn(detail)
    }

    mutating func reserveCapacity(_ count: Int) {
        bytes.reserveCapacity(count)
        allocated.reserveCapacity(count)
    }

    mutating func didCommit() {
        bytes.didCommit()
        allocated.didCommit()
    }
}

nonisolated package struct IndexSizes: Sendable {
    package struct Value: Equatable, Sendable {
        package var bytes: Int64
        package var allocated: Int64
        package var files: UInt32

        mutating func add(_ child: Value) {
            bytes = bytes.saturatingAdd(child.bytes)
            allocated = allocated.saturatingAdd(child.allocated)
            files = UInt32(clamping: UInt64(files) + UInt64(child.files))
        }
    }

    fileprivate enum Position { case total(Int), file(Int) }
    private var offsets: IndexRanks?
    package internal(set) var totals: IndexFolderTotals
    package internal(set) var files: IndexFileSizes
    package var count: Int { totals.bytes.count + files.bytes.count }
    var folderCount: Int? { offsets?.memberCount }

    init(_ detail: IndexFileDetail) {
        totals = IndexFolderTotals(detail)
        files = IndexFileSizes(detail)
        if detail == .searchableFiles { offsets = IndexRanks() }
    }

    mutating func reserveCapacity(_ entries: Int) {
        // The split is unknown until the scan reaches each tree. Untouched capacity
        // does not occupy physical pages, and the two tables grow independently.
        totals.reserveCapacity(entries)
        if offsets != nil {
            files.reserveCapacity(entries)
            offsets?.reserveCapacity(entries)
        }
    }

    mutating func append(_ value: Value, directory: Bool) {
        offsets?.append(directory)
        if directory || offsets == nil {
            totals.bytes.append(value.bytes)
            totals.allocated.append(value.allocated)
            totals.files.append(value.files)
        } else {
            files.bytes.append(value.bytes)
            files.allocated.append(value.allocated)
        }
    }

    package subscript(index: Int) -> Value {
        get {
            switch offsets?.sizePosition(index) ?? .total(index) {
            case .total(let row):
                return Value(bytes: totals.bytes[row], allocated: totals.allocated[row], files: totals.files[row])
            case .file(let row):
                return Value(bytes: files.bytes[row], allocated: files.allocated[row], files: 1)
            }
        }
        set {
            switch offsets?.sizePosition(index) ?? .total(index) {
            case .total(let row):
                totals.bytes[row] = newValue.bytes
                totals.allocated[row] = newValue.allocated
                totals.files[row] = newValue.files
            case .file(let row):
                files.bytes[row] = newValue.bytes
                files.allocated[row] = newValue.allocated
            }
        }
    }

    /// Check the partition before allowing any row lookup into the loaded buffers.
    mutating func restoreOffsets(from flags: IndexColumn<UInt16>, checkCancellation: () throws -> Void) rethrows -> Bool {
        guard count == flags.count, totals.allocated.count == totals.bytes.count,
              totals.files.count == totals.bytes.count, files.allocated.count == files.bytes.count else { return false }
        guard offsets != nil else { return files.bytes.count == 0 }
        var map = IndexRanks()
        map.reserveCapacity(count + IndexColumn<Int32>.growthHeadroom(for: count))
        for index in flags.indices {
            if index.isMultiple(of: IndexCompaction.cancellationInterval) { try checkCancellation() }
            map.append(flags[index] & IndexStore.Flag.directory != 0)
        }
        guard map.memberCount == totals.bytes.count else { return false }
        offsets = map
        return true
    }

    mutating func didCommit() {
        totals.didCommit()
        files.didCommit()
    }

    struct ByteCounts {
        fileprivate let offsets: IndexRanks?
        fileprivate let totals: IndexByteColumn.Values
        fileprivate let files: IndexByteColumn.Values

        @inline(__always)
        subscript(index: Int) -> Int64 {
            switch offsets?.sizePosition(index) ?? .total(index) {
            case .total(let row): totals[row]
            case .file(let row): files[row]
            }
        }
    }

    func withByteCounts<T>(_ body: (ByteCounts) throws -> T) rethrows -> T {
        try totals.bytes.withValues { totals in
            try files.bytes.withValues { files in
                try body(ByteCounts(offsets: offsets, totals: totals, files: files))
            }
        }
    }
}
