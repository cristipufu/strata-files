import Foundation
import StrataIndex
import StrataModel

/// Writes the previous release format to exercise upgrades and rejection of damaged snapshots.
nonisolated enum LegacyIndexWriter {
    private static let magic: UInt32 = 0x5354_5258
    private static let version: UInt32 = 8
    static func save(_ store: IndexStore, eventID: UInt64, journal: [String] = [], excluded: [String], to url: URL,
                             storage: SecureStorage.Context) throws {
        let writer = try SecureStorage.Writer(url: url, storage: storage)
        func put(_ bytes: UnsafeRawBufferPointer) { writer.write(bytes) }
        func put<T>(_ value: T) { withUnsafeBytes(of: value) { put($0) } }
        func putString(_ string: String) {
            let bytes = Array(string.utf8)
            put(UInt32(bytes.count))
            bytes.withUnsafeBytes { put($0) }
        }
        func putColumn<T>(_ column: IndexColumn<T>) {
            put(UInt64(column.count))
            column.withUnsafeBufferPointer { put(UnsafeRawBufferPointer($0)) }
        }

        store.read { store in
            put(magic)
            put(version)
            put(eventID)
            put(UInt32(journal.count))
            journal.forEach(putString)
            put(UInt32(store.roots.count))
            for root in store.roots {
                put(root.id)
                putString(root.path)
            }
            put(UInt32(excluded.count))
            excluded.forEach(putString)
            putColumn(store.parent)
            putColumn(store.firstChild)
            putColumn(store.nextSibling)
            putColumn(store.nameStart)
            putColumn(store.nameLength)
            putColumn(store.sizes.totals.bytes.wide)
            putColumn(store.sizes.totals.allocated.wide)
            putColumn(store.sizes.totals.files)
            putColumn(store.mtime)
            putColumn(store.fileKey)
            putColumn(store.flags)
            putColumn(store.names)
        }
        try writer.commit()
    }

}
