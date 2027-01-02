/// One rank map renumbers rows, links and repair cursors together. Removed
/// rows have the same position as the next surviving row.
nonisolated struct IndexCompaction {
    static let cancellationInterval = 4096
    private typealias Flag = IndexStore.Flag
    private let retained: IndexRanks
    private let flags: IndexColumn<UInt16>
    private let nameBytes: Int
    private let detail: IndexFileDetail
    let folderCount: Int

    var originalCount: Int { retained.count }
    var retainedCount: Int { retained.memberCount }
    var changesIDs: Bool { originalCount != retainedCount }

    func position(_ cursor: Int) -> Int {
        cursor == originalCount ? retainedCount : retained.position(cursor).before
    }

    enum Destination { case folder, file }

    func destination(of index: Int) -> Destination? {
        let rank = retained.position(index)
        guard rank.member else { return nil }
        return flags[rank.before] & Flag.directory != 0 ? .folder : .file
    }

    init(_ store: borrowing IndexStore.Storage, summarizing: Bool, checkCancellation: () throws -> Void) rethrows {
        self = try store.withTopology { source in
            try IndexCompaction(source, detail: store.fileDetail, summarizing: summarizing, checkCancellation: checkCancellation)
        }
    }

    init(_ source: borrowing IndexTopology, detail: IndexFileDetail, summarizing: Bool,
         checkCancellation: () throws -> Void) rethrows {
        try checkCancellation()
        var rows = IndexRanks()
        rows.reserveCapacity(source.count)
        var kept = IndexColumn<UInt16>()
        kept.reserveCapacity(source.count + IndexColumn<UInt16>.growthHeadroom(for: source.count))
        var bytes = 0, folders = 0
        for i in 0..<source.count {
            if i.isMultiple(of: Self.cancellationInterval) { try checkCancellation() }
            let previous = kept.count
            defer { rows.append(kept.count != previous) }
            // Restore a deleted root as an unread placeholder before trusting the journal.
            let parent = source.parent[i]
            guard source.isLive(Int32(i)) || (summarizing && parent == -1) else { continue }
            var flags = source.flags[i]
            if summarizing, parent >= 0 {
                let destination = rows.position(Int(parent))
                guard destination.member else { continue }
                let inherited = kept[destination.before] & Flag.summarized != 0
                if flags & Flag.directory != 0 {
                    if inherited || source.isNoise(Int32(i)) || source.isOpaquePackage(Int32(i)) {
                        flags |= Flag.summarized
                        if try source.isGeneratedFolder(at: i, checkCancellation: checkCancellation) {
                            flags |= Flag.generated
                        }
                    }
                } else if inherited {
                    // Its bytes and count are already included in every ancestor.
                    if flags & Flag.unknownAllocation != 0 { kept[destination.before] |= Flag.unknownDirectAllocation }
                    continue
                }
            }
            kept.append(flags)
            if flags & Flag.directory != 0 { folders += 1 }
            bytes += Int(source.nameLength[i])
        }
        retained = rows
        self.flags = kept
        nameBytes = bytes
        folderCount = folders
        self.detail = summarizing ? .searchableFiles : detail
    }

    func packed(_ source: borrowing IndexStore.Storage, checkCancellation: () throws -> Void) rethrows -> IndexStore.Storage {
        var store = IndexStore.Storage(fileDetail: detail)
        store.entryLimit = source.entryLimit
        store.nameByteLimit = source.nameByteLimit
        try source.withTopology { try packTopology(from: $0, into: &store, checkCancellation: checkCancellation) }
        store.sizes = try packSizes(source.sizes, checkCancellation: checkCancellation)
        store.mtime = try column(source.mtime, checkCancellation)
        store.fileKey = try column(source.fileKey, checkCancellation)
        return store
    }

    func packTopology(from source: borrowing IndexTopology, into store: inout IndexStore.Storage,
                      checkCancellation: () throws -> Void) rethrows {
        store.flags = flags
        store.roots = source.roots.compactMap { root in
            let rank = retained.position(Int(root.id))
            return rank.member ? (Int32(rank.before), root.path) : nil
        }
        store.parent = try column(source.parent, checkCancellation) { $0 < 0 ? -1 : Int32(position(Int($0))) }
        // Removed entries are already unlinked in a live store. An upgrade also skips the
        // newly omitted files, preserving the original order of every sibling list.
        func nextRetained(_ id: Int32) throws -> Int32 {
            var next = id
            var skipped = 0
            while next >= 0, !retained.contains(Int(next)) {
                skipped += 1
                if skipped.isMultiple(of: Self.cancellationInterval) { try checkCancellation() }
                next = source.nextSibling[Int(next)]
            }
            return next < 0 ? -1 : Int32(position(Int(next)))
        }
        store.firstChild = try column(source.firstChild, checkCancellation, nextRetained)
        store.nextSibling = try column(source.nextSibling, checkCancellation, nextRetained)
        try packNames(from: source, into: &store, checkCancellation: checkCancellation)
    }

    private func packSizes(_ source: borrowing IndexSizes, checkCancellation: () throws -> Void) rethrows -> IndexSizes {
        var packed = IndexSizes(detail)
        packed.reserveCapacity(retainedCount + IndexColumn<Int64>.growthHeadroom(for: retainedCount))
        for index in 0..<originalCount {
            if index.isMultiple(of: Self.cancellationInterval) { try checkCancellation() }
            guard let target = destination(of: index) else { continue }
            packed.append(source[index], directory: target == .folder)
        }
        return packed
    }

    private func packNames(from source: borrowing IndexTopology, into store: inout IndexStore.Storage,
                           checkCancellation: () throws -> Void) rethrows {
        let capacity = min(nameBytes, source.names.count)
        store.names.reserveCapacity(capacity + IndexColumn<UInt8>.growthHeadroom(for: capacity))
        store.nameStart.reserveCapacity(retainedCount + IndexColumn<UInt32>.growthHeadroom(for: retainedCount))
        store.nameLength.reserveCapacity(retainedCount + IndexColumn<UInt16>.growthHeadroom(for: retainedCount))
        for i in 0..<originalCount {
            if i.isMultiple(of: Self.cancellationInterval) { try checkCancellation() }
            guard retained.contains(i) else { continue }
            let name = UnsafeRawBufferPointer(source.name(i))
            store.appendName(name)
        }
    }

    private func column<T>(_ values: IndexColumn<T>, _ checkCancellation: () throws -> Void) rethrows -> IndexColumn<T> {
        try values.withUnsafeBufferPointer { try column($0, checkCancellation) { $0 } }
    }

    private func column<T>(_ values: UnsafeBufferPointer<T>, _ checkCancellation: () throws -> Void,
                           _ transform: (T) throws -> T) rethrows -> IndexColumn<T> {
        var packed = IndexColumn<T>()
        packed.reserveCapacity(retainedCount + IndexColumn<T>.growthHeadroom(for: retainedCount))
        for i in 0..<originalCount {
            if i.isMultiple(of: Self.cancellationInterval) { try checkCancellation() }
            if retained.contains(i) { packed.append(try transform(values[i])) }
        }
        return packed
    }
}
