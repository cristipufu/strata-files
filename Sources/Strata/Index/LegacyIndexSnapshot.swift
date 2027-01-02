import Foundation
import StrataModel

/// The v8 sealed snapshot can seed the transactional database on upgrade.
nonisolated package enum LegacyIndexSnapshot {
    private static let magic: UInt32 = 0x5354_5258
    private static let version: UInt32 = 8
    package typealias Header = IndexPersistence.Header
    package static func load(from url: URL, storage: SecureStorage.Context,
                             checkCancellation: @escaping () throws -> Void = {}) throws -> (IndexStore, Header) {
        try checkCancellation()
        let file = IndexFile(reader: try SecureStorage.Reader(url: url, storage: storage), checkCancellation: checkCancellation)
        let header = try file.header()
        let store = IndexStore()
        try store.write { store in
            try file.readColumns(into: &store)
            store.roots = header.roots
            try file.reader.finish()
            guard try IndexPersistence.validStructure(&store, checkCancellation: checkCancellation) else { throw IndexFile.Corrupt() }
            store.recountDeletedEntries()
        }
        return (store, header)
    }

    /// The index file's fields in the order they're written, each checked against its limits before it's read into
    /// memory.
    private struct IndexFile {
        struct Corrupt: Error {}
        let reader: SecureStorage.Reader
        let checkCancellation: () throws -> Void

        func value<T>(_: T.Type) throws -> T {
            try withUnsafeTemporaryAllocation(of: T.self, capacity: 1) { buffer in
                try reader.read(into: UnsafeMutableRawBufferPointer(buffer))
                return UnsafeMutableRawBufferPointer(buffer).loadUnaligned(as: T.self)
            }
        }

        func string(atMost limit: Int = 1 << 20) throws -> String {
            let length = Int(try value(UInt32.self))
            guard length <= limit else { throw Corrupt() }
            var bytes = [UInt8](repeating: 0, count: length)
            try bytes.withUnsafeMutableBytes { try reader.read(into: $0) }
            return String(decoding: bytes, as: UTF8.self)
        }

        func column<T>(_: T.Type) throws -> IndexColumn<T> {
            guard let count = Int(exactly: try value(UInt64.self)),
                  count <= reader.maximumLength / MemoryLayout<T>.stride else { throw Corrupt() }
            let headroom = IndexColumn<T>.growthHeadroom(for: count)
            guard count <= Int.max - headroom else { throw Corrupt() }
            let column = try ContiguousArray<T>(unsafeUninitializedCapacity: count + headroom) { buffer, initialized in
                let batch = (1024 * 1024) / MemoryLayout<T>.stride
                while initialized < count {
                    try checkCancellation()
                    let elements = min(batch, count - initialized)
                    let slice = buffer[initialized..<(initialized + elements)]
                    try reader.read(into: UnsafeMutableRawBufferPointer(UnsafeMutableBufferPointer(rebasing: slice)))
                    initialized += elements
                }
            }
            return IndexColumn(column)
        }

        /// The format's magic and version, then where the index's events had got to and in which journal, its roots
        /// and excluded folders.
        func header() throws -> Header {
            guard try value(UInt32.self) == magic, try value(UInt32.self) == version else { throw Corrupt() }
            var header = Header(eventID: try value(UInt64.self), journal: [], roots: [], excluded: [])
            let journalCount = Int(try value(UInt32.self))
            guard journalCount <= 10_000 else { throw Corrupt() }
            for _ in 0..<journalCount { header.journal.append(try string()) }
            let rootCount = Int(try value(UInt32.self))
            guard rootCount <= 10_000 else { throw Corrupt() }
            for _ in 0..<rootCount {
                let id = try value(Int32.self)
                header.roots.append((id, try string()))
            }
            // The index walks up from each excluded folder when it starts, so these are held to what Strata writes:
            // no more than a configuration can name several times over, and none longer than a path can be.
            let excludedCount = Int(try value(UInt32.self))
            guard excludedCount <= 1_024 else { throw Corrupt() }
            for _ in 0..<excludedCount { header.excluded.append(try string(atMost: Int(PATH_MAX))) }
            return header
        }

        /// The store's columns, every one as long as the first.
        func readColumns(into store: inout IndexStore.Storage) throws {
            store.parent = try column(Int32.self)
            store.firstChild = try column(Int32.self)
            store.nextSibling = try column(Int32.self)
            store.nameStart = try column(UInt32.self)
            store.nameLength = try column(UInt16.self)
            store.sizes.totals.bytes = IndexByteColumn(flat: try column(Int64.self))
            store.sizes.totals.allocated = IndexByteColumn(flat: try column(Int64.self))
            store.sizes.totals.files = try column(UInt32.self)
            store.mtime = try column(UInt32.self)
            store.fileKey = try column(UInt32.self)
            store.flags = try column(UInt16.self)
            store.names = try column(UInt8.self)
            let count = store.parent.count
            guard [store.firstChild.count, store.nextSibling.count, store.nameStart.count, store.nameLength.count,
                   store.sizes.totals.bytes.count, store.sizes.totals.allocated.count, store.sizes.totals.files.count, store.mtime.count, store.fileKey.count,
                   store.flags.count].allSatisfy({ $0 == count })
            else { throw Corrupt() }
        }
    }

}
