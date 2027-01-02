import Foundation

/// Stable identifiers in the on-disk block table.
nonisolated enum IndexField: Int {
    case parent = 0, firstChild = 1, nextSibling = 2, nameStart = 3, nameLength = 4, size = 5
    case allocated = 6, fileCount = 7, mtime = 8, fileKey = 9, flags = 10, names = 11
    case folderBytes = 12, wideFolderBytes = 13, folderAllocated = 14, wideFolderAllocated = 15
    case fileBytes = 16, wideFileBytes = 17, fileAllocated = 18, wideFileAllocated = 19
}

/// Each base block and each pending patch must be consumed exactly once, in the same read transaction.
nonisolated struct IndexBlockReader {
    private var queries: ArraySlice<IndexDatabase.Statement>
    private var patches: [IndexDeltaBatch.Block: [Data]]
    private let checkCancellation: () throws -> Void
    var finished: Bool { queries.isEmpty && patches.isEmpty }

    init(_ database: IndexDatabase, patches: [IndexDeltaBatch.Block: [Data]], topologyFirst: Bool,
         checkCancellation: @escaping () throws -> Void) throws {
        self.checkCancellation = checkCancellation
        self.patches = patches
        func blocks(_ filter: String) throws -> IndexDatabase.Statement {
            try database.prepare("SELECT col, part, data FROM blocks \(filter) ORDER BY col, part")
        }
        if topologyFirst {
            // Three disjoint ranges of the primary key. Sorting the old blobs into this order
            // would require a temporary copy of the entire index.
            let start = IndexField.size.rawValue, end = IndexField.flags.rawValue
            queries = try [blocks("WHERE col < \(start)"), blocks("WHERE col >= \(end)"),
                           blocks("WHERE col >= \(start) AND col < \(end)")]
        } else {
            queries = try [blocks("")]
        }
        try advance()
    }

    private mutating func advance() throws {
        while let query = queries.first {
            if try query.next() { return }
            queries.removeFirst()
        }
    }

    private mutating func copy(_ field: IndexField, part: Int, into destination: UnsafeMutableRawBufferPointer) throws {
        try checkCancellation()
        let key = IndexDeltaBatch.Block(field: field.rawValue, part: part)
        let base = try queries.first.flatMap { query in
            try query.integer(at: 0) == key.field && query.integer(at: 1) == key.part ? query : nil
        }
        if let edits = patches.removeValue(forKey: key) {
            var block = try base?.data(at: 2) ?? Data()
            for edit in edits { try IndexBlockPatch.apply(edit, to: &block) }
            guard block.count == destination.count else { throw IndexDatabase.Failure.invalidIndex }
            _ = block.copyBytes(to: destination)
        } else {
            guard let base else { throw IndexDatabase.Failure.invalidIndex }
            try base.copyBytes(at: 2, into: destination)
        }
        if base != nil { try advance() }
    }

    mutating func load<T>(_ field: IndexField, count: Int) throws -> IndexColumn<T> {
        let headroom = IndexColumn<T>.growthHeadroom(for: count)
        let values = try ContiguousArray<T>(unsafeUninitializedCapacity: count + headroom) { buffer, initialized in
            try fill(field, into: UnsafeMutableBufferPointer(rebasing: buffer.prefix(count)), initialized: &initialized)
        }
        return IndexColumn(values)
    }

    mutating func loadSizes(_ field: IndexField, _ wide: IndexField, count: Int) throws -> IndexByteColumn {
        let words: IndexColumn<Int32> = try load(field, count: count)
        let check = checkCancellation
        guard let column = try IndexByteColumn(words: words, checkCancellation: check, loadWide: { try load(wide, count: $0) }) else {
            throw IndexDatabase.Failure.invalidIndex
        }
        return column
    }

    private mutating func fill<T: FixedWidthInteger & Sendable>(_ field: IndexField, into buffer: UnsafeMutableBufferPointer<T>,
                                                              initialized: inout Int) throws {
        let capacity = IndexColumn<T>.blockCapacity
        while initialized < buffer.count {
            let elements = min(capacity, buffer.count - initialized)
            let part = UnsafeMutableBufferPointer(rebasing: buffer[initialized..<(initialized + elements)])
            try copy(field, part: initialized / capacity, into: UnsafeMutableRawBufferPointer(part))
            initialized += elements
        }
    }

    /// The full topology can exceed a gigabyte. Keep it outside the allocator's
    /// free lists, and return its pages before reading any sizes, dates or file keys.
    mutating func withFlatTopology<T>(roots: [IndexTopology.Root], count: Int, nameBytes: Int,
                                     _ body: (borrowing IndexTopology) throws -> T) throws -> T {
        try checkCancellation()
        // The metadata has already bounded these lengths to Int32 and UInt32.
        // Four 32-bit columns precede the two 16-bit columns and the name bytes.
        let stride = 4 * MemoryLayout<UInt32>.stride + 2 * MemoryLayout<UInt16>.stride
        let capacity = max(1, count * stride + nameBytes)
        guard let address = mmap(nil, capacity, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0),
              address != MAP_FAILED else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOMEM) }
        defer { munmap(address, capacity) }
        var remaining = UnsafeMutableRawBufferPointer(start: address, count: capacity)
        func read<Value: FixedWidthInteger & Sendable>(_ field: IndexField) throws -> UnsafeMutableBufferPointer<Value> {
            let bytes = count * MemoryLayout<Value>.stride
            guard bytes <= remaining.count else { throw IndexDatabase.Failure.invalidIndex }
            let slice = UnsafeMutableRawBufferPointer(rebasing: remaining.prefix(bytes))
            remaining = UnsafeMutableRawBufferPointer(rebasing: remaining.dropFirst(bytes))
            let values = slice.bindMemory(to: Value.self)
            var initialized = 0
            try fill(field, into: values, initialized: &initialized)
            return values
        }
        let parent: UnsafeBufferPointer<Int32> = try UnsafeBufferPointer(read(.parent))
        let first: UnsafeBufferPointer<Int32> = try UnsafeBufferPointer(read(.firstChild))
        let next: UnsafeBufferPointer<Int32> = try UnsafeBufferPointer(read(.nextSibling))
        let starts: UnsafeMutableBufferPointer<UInt32> = try read(.nameStart)
        let lengths: UnsafeBufferPointer<UInt16> = try UnsafeBufferPointer(read(.nameLength))
        let flags: UnsafeBufferPointer<UInt16> = try UnsafeBufferPointer(read(.flags))
        let pool = UnsafeMutableRawBufferPointer(rebasing: remaining.prefix(nameBytes)).bindMemory(to: UInt8.self)
        let names = try readFlatNames(starts: starts, lengths: lengths, into: pool)
        return try body(IndexTopology(roots: roots, parent: parent, firstChild: first, nextSibling: next,
                                      nameStart: UnsafeBufferPointer(starts), nameLength: lengths, flags: flags, names: names))
    }

    /// Check the old contiguous offsets before replacing them. Only cache misses
    /// touch pages of the mapping, even for files needed just to validate sibling lists.
    private mutating func readFlatNames(starts: UnsafeMutableBufferPointer<UInt32>, lengths: UnsafeBufferPointer<UInt16>,
                                        into pool: UnsafeMutableBufferPointer<UInt8>) throws -> UnsafeBufferPointer<UInt8> {
        var layout = IndexNameLayout(.allFiles, available: pool.count)
        var cache = IndexNameCache()
        var written = 0
        var buffer = [UInt8](repeating: 0, count: Int(UInt16.max) + IndexBlockLayout.byteCapacity)
        try buffer.withUnsafeMutableBytes { bytes in
            var window = NameWindow(bytes: bytes, total: pool.count)
            for i in starts.indices {
                if i.isMultiple(of: IndexCompaction.cancellationInterval) { try checkCancellation() }
                guard layout.accepts(offset: starts[i], length: lengths[i]) else {
                    throw IndexDatabase.Failure.invalidIndex
                }
                let name = try window.next(length: Int(lengths[i]), reader: &self)
                let stored = UnsafeBufferPointer(rebasing: pool.prefix(written))
                if let offset = cache.existingOffset(for: name, in: stored) {
                    starts[i] = offset
                } else {
                    starts[i] = UInt32(written)
                    let range = written..<(written + name.count)
                    let destination = UnsafeMutableBufferPointer(rebasing: pool[range])
                    UnsafeMutableRawBufferPointer(destination).copyMemory(from: name)
                    written = range.upperBound
                }
            }
        }
        guard layout.byteCount == pool.count else { throw IndexDatabase.Failure.invalidIndex }
        return UnsafeBufferPointer(rebasing: pool.prefix(written))
    }

    /// A name can span several blocks. Keep its unfinished suffix until the next
    /// block arrives and lend the completed bytes only until the next call.
    private struct NameWindow {
        let bytes: UnsafeMutableRawBufferPointer
        let total: Int
        private var start = 0
        private var end = 0
        private var loaded = 0

        init(bytes: UnsafeMutableRawBufferPointer, total: Int) {
            self.bytes = bytes
            self.total = total
        }

        mutating func next(length: Int, reader: inout IndexBlockReader) throws -> UnsafeRawBufferPointer {
            if end - start < length {
                let pending = UnsafeRawBufferPointer(rebasing: bytes[start..<end])
                bytes.copyMemory(from: pending)
                end = pending.count
                start = 0
                let capacity = IndexBlockLayout.byteCapacity
                while end < length {
                    let count = min(capacity, total - loaded)
                    guard count > 0 else { throw IndexDatabase.Failure.invalidIndex }
                    let destination = UnsafeMutableRawBufferPointer(rebasing: bytes[end..<(end + count)])
                    try reader.copy(.names, part: loaded / capacity, into: destination)
                    end += count
                    loaded += count
                }
            }
            defer { start += length }
            return UnsafeRawBufferPointer(rebasing: bytes[start..<(start + length)])
        }
    }

    /// During conversion the mapping is already known. Avoid allocating even one old
    /// value column alongside the compact store. Still check values in discarded rows.
    private mutating func visit<T: FixedWidthInteger & Sendable>(_ field: IndexField, _ type: T.Type,
                                                                mapping: IndexCompaction,
                                                                keep: (IndexCompaction.Destination, T) -> Void) throws {
        let capacity = IndexColumn<T>.blockCapacity
        var block = [T](repeating: 0, count: capacity)
        for start in stride(from: 0, to: mapping.originalCount, by: capacity) {
            let count = min(capacity, mapping.originalCount - start)
            try block.withUnsafeMutableBufferPointer { buffer in
                let part = UnsafeMutableBufferPointer(rebasing: buffer.prefix(count))
                try copy(field, part: start / capacity, into: UnsafeMutableRawBufferPointer(part))
                for offset in part.indices {
                    let value = part[offset]
                    guard value >= 0 else { throw IndexDatabase.Failure.invalidIndex }
                    if let target = mapping.destination(of: start + offset) { keep(target, value) }
                }
            }
        }
    }

    private mutating func sizes(_ field: IndexField, mapping: IndexCompaction) throws
        -> (folders: IndexByteColumn, files: IndexByteColumn) {
        var folders = IndexByteColumn(.searchableFiles), files = IndexByteColumn(.searchableFiles)
        let fileCount = mapping.retainedCount - mapping.folderCount
        folders.reserveCapacity(mapping.folderCount + IndexColumn<Int32>.growthHeadroom(for: mapping.folderCount))
        files.reserveCapacity(fileCount + IndexColumn<Int32>.growthHeadroom(for: fileCount))
        try visit(field, Int64.self, mapping: mapping) { destination, value in
            switch destination {
            case .folder: folders.append(value)
            case .file: files.append(value)
            }
        }
        return (folders, files)
    }

    private mutating func retained(_ field: IndexField, mapping: IndexCompaction) throws -> IndexColumn<UInt32> {
        var packed = IndexColumn<UInt32>()
        let count = field == .fileCount ? mapping.folderCount : mapping.retainedCount
        packed.reserveCapacity(count + IndexColumn<UInt32>.growthHeadroom(for: count))
        try visit(field, UInt32.self, mapping: mapping) { destination, value in
            if field != .fileCount || destination == .folder { packed.append(value) }
        }
        return packed
    }

    mutating func importValues(into store: inout IndexStore.Storage, mapping: IndexCompaction) throws {
        (store.sizes.totals.bytes, store.sizes.files.bytes) = try sizes(.size, mapping: mapping)
        (store.sizes.totals.allocated, store.sizes.files.allocated) = try sizes(.allocated, mapping: mapping)
        store.sizes.totals.files = try retained(.fileCount, mapping: mapping)
        store.mtime = try retained(.mtime, mapping: mapping)
        store.fileKey = try retained(.fileKey, mapping: mapping)
    }
}
