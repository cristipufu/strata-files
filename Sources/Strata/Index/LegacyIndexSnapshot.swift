import Foundation
import StrataModel

/// The v8 sealed snapshot can seed the transactional database on upgrade.
nonisolated package enum LegacyIndexSnapshot {
    private static let magic: UInt32 = 0x5354_5258
    private static let version: UInt32 = 8
    package typealias Header = IndexPersistence.Header
    package static func load(from url: URL, storage: SecureStorage.Context) throws -> (IndexStore, Header) {
        let file = IndexFile(reader: try SecureStorage.Reader(url: url, storage: storage))
        let header = try file.header()
        let store = IndexStore()
        try store.write { store in
            try file.readColumns(into: &store)
            store.roots = header.roots
            try file.reader.finish()
            guard IndexPersistence.validStructure(store) else { throw IndexFile.Corrupt() }
            store.recountDeletedEntries()
        }
        return (store, header)
    }

    /// The index file's fields in the order they're written, each checked against its limits before it's read into
    /// memory.
    private struct IndexFile {
        struct Corrupt: Error {}
        let reader: SecureStorage.Reader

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
            var failure: Error?
            // Leave modest, untouched growth room so a burst of new files after loading doesn't copy every column.
            let headroom = count < 4096 ? 0 : min(max(1024, count / 8), (16 * 1024 * 1024) / MemoryLayout<T>.stride)
            guard count <= Int.max - headroom else { throw Corrupt() }
            let column = ContiguousArray<T>(unsafeUninitializedCapacity: count + headroom) { buffer, initialized in
                do {
                    try reader.read(into: UnsafeMutableRawBufferPointer(start: buffer.baseAddress,
                                                                       count: count * MemoryLayout<T>.stride))
                    initialized = count
                } catch {
                    failure = error
                    initialized = 0
                }
            }
            if let failure { throw failure }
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
            store.size = try column(Int64.self)
            store.allocated = try column(Int64.self)
            store.fileCount = try column(UInt32.self)
            store.mtime = try column(UInt32.self)
            store.fileKey = try column(UInt32.self)
            store.flags = try column(UInt16.self)
            store.names = try column(UInt8.self)
            let count = store.parent.count
            guard [store.firstChild.count, store.nextSibling.count, store.nameStart.count, store.nameLength.count,
                   store.size.count, store.allocated.count, store.fileCount.count, store.mtime.count, store.fileKey.count,
                   store.flags.count].allSatisfy({ $0 == count })
            else { throw Corrupt() }
        }
    }

}
