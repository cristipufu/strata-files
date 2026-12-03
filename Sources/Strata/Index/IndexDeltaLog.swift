import Foundation

/// A sparse overwrite within one 16 KiB snapshot block. Offsets and lengths are little-endian UInt16s.
nonisolated struct IndexBlockPatch {
    private(set) var data = Data()

    mutating func append(offset: Int, bytes: UnsafeRawBufferPointer) {
        for value in [offset, bytes.count] {
            var word = UInt16(value).littleEndian
            withUnsafeBytes(of: &word) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: bytes)
    }

    static func apply(_ patch: Data, to block: inout Data) throws {
        guard !patch.isEmpty, block.count <= IndexBlockLayout.byteCapacity else { throw IndexDatabase.Failure.invalidIndex }
        try patch.withUnsafeBytes { bytes in
            var cursor = 0, previousEnd = 0
            while cursor < bytes.count {
                guard bytes.count - cursor >= 4 else { throw IndexDatabase.Failure.invalidIndex }
                let offset = Int(UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: cursor, as: UInt16.self)))
                let count = Int(UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: cursor + 2, as: UInt16.self)))
                cursor += 4
                guard count > 0, count <= bytes.count - cursor, offset >= previousEnd,
                      offset <= block.count, offset + count <= IndexBlockLayout.byteCapacity else { throw IndexDatabase.Failure.invalidIndex }
                block.replaceSubrange(offset..<min(block.count, offset + count), with: bytes[cursor..<(cursor + count)])
                previousEnd = offset + count
                cursor += count
            }
        }
    }
}

/// One charge covers the encoded values and the index keys for an entry. This bounds tiny writes as well as blobs.
nonisolated struct IndexDeltaBatch {
    struct Block: Hashable { let field: Int; let part: Int }
    struct Entry { let block: Block; var patch = IndexBlockPatch() }
    struct TooLarge: Error {}
    static let entryCharge = 64
    private(set) var entries: [Entry] = []
    private(set) var charge = 0

    mutating func append(field: Int, part: Int, offset: Int, bytes: UnsafeRawBufferPointer) throws {
        let block = Block(field: field, part: part)
        let isNew = entries.last?.block != block
        charge += bytes.count + 4 + (isNew ? Self.entryCharge : 0)
        guard charge <= IndexDeltaLog.maximumBatch else { throw TooLarge() }
        if isNew { entries.append(Entry(block: block)) }
        entries[entries.count - 1].patch.append(offset: offset, bytes: bytes)
    }
}

/// One encrypted database owns the base, pending edits and filesystem cursor. Folds preserve logical contents,
/// so they can be independently committed, interrupted and resumed before a subsequent checkpoint.
nonisolated struct IndexDeltaLog {
    typealias Block = IndexDeltaBatch.Block
    static let maximumBatch = 2 * 1024 * 1024
    static let maximumBacklog = 4 * 1024 * 1024
    private static let foldThreshold = maximumBacklog / 2
    private static let blocksPerFold = 24
    private static let rowsPerFold = 256
    private static let bytesPerFold = 256 * 1024
    let database: IndexDatabase

    func create() throws {
        try database.execute("CREATE TABLE edits(id INTEGER PRIMARY KEY, col INTEGER NOT NULL, part INTEGER NOT NULL, data BLOB NOT NULL)")
        try database.execute("CREATE TABLE edit_budget(id INTEGER PRIMARY KEY CHECK(id=1), bytes INTEGER NOT NULL)")
        try database.execute("INSERT INTO edit_budget VALUES(1,0)")
    }

    /// Runs on an existing store under the directory's writer lock. Read-only opens keep its schema intact.
    func removeLegacyLookup() throws {
        let exists: Bool
        do {
            let query = try database.prepare("SELECT 1 FROM sqlite_schema WHERE type='index' AND tbl_name='edits' AND name='edits_by_block'")
            exists = try query.next()
        }
        if exists { try database.execute("DROP INDEX edits_by_block") }
    }

    private func backlog() throws -> Int {
        let query = try database.prepare("SELECT bytes FROM edit_budget WHERE id=1")
        guard try query.next() else { throw IndexDatabase.Failure.invalidIndex }
        let count = try query.integer(at: 0)
        guard (0...Self.maximumBacklog).contains(count) else { throw IndexDatabase.Failure.invalidIndex }
        return count
    }

    private func charge(_ amount: Int) throws {
        let update = try database.prepare("UPDATE edit_budget SET bytes = bytes + ? WHERE id=1")
        try update.integer(amount, at: 1)
        try update.run()
    }

    func clear() throws {
        try database.execute("DELETE FROM edits")
        try database.execute("UPDATE edit_budget SET bytes=0 WHERE id=1")
    }

    func append(_ batch: IndexDeltaBatch, checkCancellation: () throws -> Void) throws {
        guard !batch.entries.isEmpty else { return }
        let insert = try database.prepare("INSERT INTO edits(col,part,data) VALUES(?,?,?)")
        for entry in batch.entries {
            try checkCancellation()
            try insert.integer(entry.block.field, at: 1)
            try insert.integer(entry.block.part, at: 2)
            try entry.patch.data.withUnsafeBytes { try insert.write(bytes: $0, at: 3) }
        }
        try charge(batch.charge)
    }

    func makeRoom(for batch: IndexDeltaBatch?, checkCancellation: () throws -> Void) throws {
        // A cursor-only save needs no room. A nil batch explicitly drains all pending changes.
        if let batch, batch.entries.isEmpty { return }
        var pending = try backlog()
        let ceiling = batch.map { Self.maximumBacklog - $0.charge } ?? 0
        guard pending > ceiling || pending >= Self.foldThreshold else { return }
        var lookup = try FoldLookup(database: database, pending: pending, checkCancellation: checkCancellation)
        repeat {
            try checkCancellation()
            let retired = try database.transaction(writing: true) {
                let retired = try fold(using: &lookup, checkCancellation: checkCancellation)
                guard retired > 0, retired <= pending else { throw IndexDatabase.Failure.invalidIndex }
                try charge(-retired)
                return retired
            }
            pending -= retired
        } while pending > ceiling
    }

    /// Keep a hot block's changes together so repeated edits pay for one base rewrite. Each transaction has
    /// independent limits on distinct blocks, decoded bytes and rows, including a single unusually fragmented block.
    private func fold(using lookup: inout FoldLookup, checkCancellation: () throws -> Void) throws -> Int {
        var keys: [Block] = []
        do {
            let oldest = try database.prepare("SELECT col,part FROM edits ORDER BY id LIMIT \(Self.blocksPerFold)")
            while try oldest.next() {
                let key = Block(field: try oldest.integer(at: 0), part: try oldest.integer(at: 1))
                if !keys.contains(key) { keys.append(key) }
            }
        }
        let read = try database.prepare("SELECT data FROM edits WHERE id=?")
        let remove = try database.prepare("DELETE FROM edits WHERE id=?")
        var rows = 0, retired = 0
        for key in keys {
            try checkCancellation()
            if rows >= Self.rowsPerFold || retired >= Self.bytesPerFold { break }
            let base = try selectBlock("SELECT data FROM blocks WHERE col=? AND part=?", key)
            var block = try base.next() ? base.data(at: 0) : Data()
            guard lookup.contains(key) else { throw IndexDatabase.Failure.invalidIndex }
            while rows < Self.rowsPerFold, retired < Self.bytesPerFold, let id = lookup.takeOldest(for: key) {
                try checkCancellation()
                try read.integer(id, at: 1)
                guard try read.next() else { throw IndexDatabase.Failure.invalidIndex }
                let patch = try read.data(at: 0)
                read.reset()
                try IndexBlockPatch.apply(patch, to: &block)
                try remove.integer(id, at: 1)
                try remove.run()
                retired += patch.count + IndexDeltaBatch.entryCharge
                rows += 1
            }
            let write = try selectBlock("INSERT INTO blocks VALUES(?,?,?) ON CONFLICT(col,part) DO UPDATE SET data=excluded.data", key)
            try block.withUnsafeBytes { try write.write(bytes: $0, at: 3) }
        }
        return retired
    }

    private func selectBlock(_ sql: String, _ key: Block) throws -> IndexDatabase.Statement {
        let statement = try database.prepare(sql)
        try statement.integer(key.field, at: 1)
        try statement.integer(key.part, at: 2)
        return statement
    }

    func replay(checkCancellation: () throws -> Void) throws -> [Block: [Data]] {
        let expected = try backlog()
        var charge = 0
        var patches: [Block: [Data]] = [:]
        let changes = try database.prepare("SELECT col,part,data FROM edits ORDER BY id")
        while try changes.next() {
            try checkCancellation()
            let patch = try changes.data(at: 2)
            charge += patch.count + IndexDeltaBatch.entryCharge
            guard charge <= expected else { throw IndexDatabase.Failure.invalidIndex }
            let key = Block(field: try changes.integer(at: 0), part: try changes.integer(at: 1))
            patches[key, default: []].append(patch)
        }
        guard charge == expected else { throw IndexDatabase.Failure.invalidIndex }
        return patches
    }
}

/// Owned by one maintenance pass under the directory's writer lock. Only row IDs are retained.
nonisolated private struct FoldLookup {
    typealias Block = IndexDeltaBatch.Block
    private var ids: [Block: [Int]] = [:]

    init(database: IndexDatabase, pending: Int, checkCancellation: () throws -> Void) throws {
        let rows = try database.prepare("SELECT id,col,part,length(data) FROM edits ORDER BY id DESC")
        var remaining = pending
        while try rows.next() {
            try checkCancellation()
            let size = try rows.integer(at: 3)
            guard size > 0, size <= remaining - IndexDeltaBatch.entryCharge else { throw IndexDatabase.Failure.invalidIndex }
            remaining -= size + IndexDeltaBatch.entryCharge
            let block = Block(field: try rows.integer(at: 1), part: try rows.integer(at: 2))
            ids[block, default: []].append(try rows.integer(at: 0))
        }
        guard remaining == 0 else { throw IndexDatabase.Failure.invalidIndex }
    }

    func contains(_ block: Block) -> Bool { ids[block]?.isEmpty == false }

    mutating func takeOldest(for block: Block) -> Int? { ids[block]?.popLast() }
}
