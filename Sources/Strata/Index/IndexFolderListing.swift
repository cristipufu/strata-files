import Foundation
import StrataSupport

/// Temporary folder searches need every name. The persistent worker can answer sizes from the
/// directory rows alone in trees where file names are excluded from ordinary searches.
nonisolated package enum IndexFileDetail: String, Codable, Sendable {
    case allFiles
    case searchableFiles
}

/// A complete set of immediate files. Unknown allocation is independent of the sum of known bytes.
nonisolated struct IndexFileTotals: Sendable {
    private(set) var bytes: Int64 = 0
    private(set) var allocated: Int64 = 0
    private(set) var files: UInt32 = 0
    private(set) var unknownAllocation = false

    var value: IndexSizes.Value { .init(bytes: bytes, allocated: allocated, files: files) }

    mutating func add(_ item: ScannedItem) {
        bytes = bytes.saturatingAdd(max(0, item.size))
        allocated = allocated.saturatingAdd(max(0, item.allocatedSize ?? 0))
        files = UInt32(clamping: UInt64(files) + 1)
        if item.allocatedSize == nil { unknownAllocation = true }
    }
}

/// A scan and a refresh apply the same retention rule before taking the write lock. In a summarized
/// folder, offsets of retained subfolders still refer to the reader's original name buffer.
nonisolated struct IndexFolderListing: Sendable {
    let items: [ScannedItem]
    let names: [UInt8]
    let folderKinds: [IndexFolderKind]
    let directFiles: IndexFileTotals?
    let selectedNames: Set<String>?
    let prefix: String

    init?(items: [ScannedItem], names: [UInt8], path: String, summarizing: Bool, selectedNames: Set<String>? = nil) {
        guard !summarizing || selectedNames == nil,
              items.allSatisfy({ $0.hasName(in: names.count) }) else { return nil }
        prefix = path.hasSuffix("/") ? path : path + "/"
        self.selectedNames = selectedNames
        if summarizing {
            var totals = IndexFileTotals()
            var folders: [ScannedItem] = []
            for item in items {
                if item.isDirectory { folders.append(item) }
                else { totals.add(item) }
            }
            directFiles = totals
            self.items = folders
            self.names = folders.isEmpty ? [] : names
            // A build inside Library still waits for quiet. Its marker is in the full listing.
            folderKinds = names.withUnsafeBytes { IndexFolderKind.classify(folders, nameBuffer: $0, among: items) }
        } else {
            directFiles = nil
            self.items = items
            self.names = names
            folderKinds = names.withUnsafeBytes { IndexFolderKind.classify(items, nameBuffer: $0) }
        }
    }

    func name(of item: ScannedItem) -> String {
        String(decoding: names[item.nameRange], as: UTF8.self)
    }

    func path(of item: ScannedItem) -> String {
        prefix + name(of: item)
    }
}

nonisolated extension IndexStore.Storage {
    /// A scan has not folded descendants yet. The reverse pass will add them to these values.
    mutating func finishScan(of id: Int32, directFiles: IndexFileTotals?) {
        let i = Int(id)
        flags[i] &= ~(IndexStore.Flag.unreadDirectory | IndexStore.Flag.unknownAllocation | IndexStore.Flag.unknownDirectAllocation)
        guard let directFiles else { return }
        sizes[i] = directFiles.value
        if directFiles.unknownAllocation {
            flags[i] |= IndexStore.Flag.unknownDirectAllocation | IndexStore.Flag.unknownAllocation
        }
    }

    /// The indexed children of a summarized directory are all folders. Reuse their current totals
    /// and replace only the direct file contribution.
    mutating func replaceDirectFiles(_ totals: IndexFileTotals, in id: Int32) -> Bool {
        let i = Int(id)
        var combined = totals.value
        var child = firstChild[i]
        while child >= 0 {
            let c = Int(child)
            combined.add(sizes[c])
            child = nextSibling[c]
        }
        let wasUnknown = flags[i] & IndexStore.Flag.unknownDirectAllocation != 0
        if totals.unknownAllocation { flags[i] |= IndexStore.Flag.unknownDirectAllocation }
        else { flags[i] &= ~IndexStore.Flag.unknownDirectAllocation }
        let previous = sizes[i]
        let bytesDelta = combined.bytes - previous.bytes
        let allocationDelta = combined.allocated - previous.allocated
        let filesDelta = Int64(combined.files) - Int64(previous.files)
        propagateTotals(from: id, bytes: bytesDelta, files: filesDelta, allocatedBytes: allocationDelta)
        return bytesDelta != 0 || allocationDelta != 0 || filesDelta != 0 || wasUnknown != totals.unknownAllocation
    }

    /// Exclusions and missing roots leave an unread placeholder, including when all children
    /// were represented solely by the folder's totals.
    mutating func emptyAndMarkUnread(_ id: Int32) -> Bool {
        let i = Int(id)
        let wasRead = flags[i] & IndexStore.Flag.unreadDirectory == 0
        flags[i] |= IndexStore.Flag.unreadDirectory
        let contents = children(of: id)
        removeChildren(contents, of: id)
        let cleared = summarizesFiles(in: id) && replaceDirectFiles(IndexFileTotals(), in: id)
        refreshAllocationKnown(from: id)
        return wasRead || cleared || !contents.isEmpty
    }
}

nonisolated extension ScannedItem {
    /// Check by subtraction first. A malformed length must never wrap the end of a raw slice.
    func hasName(in byteCount: Int) -> Bool {
        nameOffset >= 0 && nameLength > 0 && nameOffset <= byteCount && nameLength <= byteCount - nameOffset
    }

    /// Used only after a listing or append has validated every item.
    var nameRange: Range<Int> { nameOffset..<(nameOffset + nameLength) }
}
