import Foundation
import StrataSupport

/// One directory entry as read by the scanner, before it gets an id.
nonisolated package struct ScannedItem: Sendable {
    package var nameOffset: Int
    package var nameLength: Int
    package var isDirectory: Bool
    package var isPackage: Bool
    package var isSymlink: Bool
    package var isHidden: Bool
    package var isMountPoint: Bool
    package var size: Int64
    package var allocatedSize: Int64?
    package var mtime: UInt32
    /// The file system's ID for the item, folded to 32 bits: tells a folder apart from another swapped into its name.
    package var fileKey: UInt32 = 0

    package init(nameOffset: Int, nameLength: Int, isDirectory: Bool, isPackage: Bool, isSymlink: Bool,
                 isHidden: Bool, isMountPoint: Bool, size: Int64, mtime: UInt32, fileKey: UInt32 = 0, allocatedSize: Int64? = nil) {
        self.nameOffset = nameOffset
        self.nameLength = nameLength
        self.isDirectory = isDirectory
        self.isPackage = isPackage
        self.isSymlink = isSymlink
        self.isHidden = isHidden
        self.isMountPoint = isMountPoint
        self.size = size
        self.allocatedSize = allocatedSize
        self.mtime = mtime
        self.fileKey = fileKey
    }
}

/// Folders and searchable files under the indexed roots, stored column by column so millions of entries stay compact
/// and fast to scan. Only folders have a file count in the persistent index.
///
/// Children always get larger ids than their parent, which lets folder sizes be summed in one reverse pass.
/// Deleted entries keep their IDs until the worker publishes a new, compacted store.
/// Columns are private to a readers–writer lock. Read scopes borrow storage; write scopes alone may mutate it.
nonisolated package final class IndexStore: @unchecked Sendable {
    package enum Flag {
        package static let directory: UInt16 = 1 << 0
        package static let package: UInt16 = 1 << 1
        package static let symlink: UInt16 = 1 << 2
        package static let hidden: UInt16 = 1 << 3
        /// Inside build output, caches, VCS internals or ~/Library: indexed for sizes, kept out of search by default.
        package static let noise: UInt16 = 1 << 4
        package static let deleted: UInt16 = 1 << 5
        /// The name has non-ASCII bytes, so search also compares it Unicode-aware (accents, NFC/NFD, non-Latin case).
        package static let unicodeName: UInt16 = 1 << 6
        /// The allocated column sums known values; this bit prevents publishing an incomplete total.
        package static let unknownAllocation: UInt16 = 1 << 7
        package static let unreadDirectory: UInt16 = 1 << 8
        package static let mountPoint: UInt16 = 1 << 9
        /// Children are folders only. Direct files contribute to the totals without individual rows.
        package static let summarized: UInt16 = 1 << 10
        static let unknownDirectAllocation: UInt16 = 1 << 11
        /// A generated tree can wait for quiet even when a containing folder already omits file names.
        static let generated: UInt16 = 1 << 12
    }

    private let persistenceLock = NSLock()
    private var editRevision: UInt64 = 0
    private var storage: Storage
    private let lock = UnsafeMutablePointer<pthread_rwlock_t>.allocate(capacity: 1)

    package init(fileDetail: IndexFileDetail = .allFiles) {
        storage = Storage(fileDetail: fileDetail)
        pthread_rwlock_init(lock, nil)
    }

    private init(storage: consuming Storage) {
        self.storage = consume storage
        pthread_rwlock_init(lock, nil)
    }

    deinit {
        pthread_rwlock_destroy(lock)
        lock.deallocate()
    }

    package func read<T>(_ body: (borrowing Storage) throws -> T) rethrows -> T {
        pthread_rwlock_rdlock(lock)
        defer { pthread_rwlock_unlock(lock) }
        return try body(storage)
    }

    /// UI reads keep their last value while a writer owns or is waiting for the index.
    package func tryRead<T>(_ body: (borrowing Storage) throws -> T) rethrows -> T? {
        guard pthread_rwlock_tryrdlock(lock) == 0 else { return nil }
        defer { pthread_rwlock_unlock(lock) }
        return try body(storage)
    }

    package func write<T>(_ body: (inout Storage) throws -> T) rethrows -> T {
        pthread_rwlock_wrlock(lock)
        defer { pthread_rwlock_unlock(lock) }
        editRevision &+= 1
        return try body(&storage)
    }

    struct Commit { let revision: UUID; let columnBytes: Int }

    /// Searches can borrow the same columns throughout a disk transaction. Between releasing that
    /// read lock and acknowledging the commit, a writer may arrive: keep its dirty blocks for retry.
    func persist(_ transaction: (borrowing Storage) throws -> Commit) throws -> Int {
        try persistenceLock.withLock {
            let (commit, revision) = try read { (try transaction($0), editRevision) }
            pthread_rwlock_wrlock(lock)
            defer { pthread_rwlock_unlock(lock) }
            storage.databaseRevision = commit.revision
            if editRevision == revision { storage.clearCommittedBlocks() }
            return commit.columnBytes
        }
    }

    package static func estimatedEntries(under paths: [String]) -> Int { Storage.estimatedEntries(under: paths) }
    package typealias Columns = Storage.Columns

    /// The store never hands out its storage by value. Returning an individual column makes an explicit, safe
    /// copy-on-write snapshot; ordinary reads and writes borrow the original buffers without retaining a snapshot.
    package struct Storage: ~Copyable {
        private(set) var fileDetail: IndexFileDetail

        init(fileDetail: IndexFileDetail) {
            self.fileDetail = fileDetail
            sizes = IndexSizes(fileDetail)
        }

        package var parent = IndexColumn<Int32>()
        package var firstChild = IndexColumn<Int32>()
        package var nextSibling = IndexColumn<Int32>()
        package var nameStart = IndexColumn<UInt32>()
        package var nameLength = IndexColumn<UInt16>()
        package var sizes: IndexSizes
        package var mtime = IndexColumn<UInt32>()
        /// `ScannedItem.fileKey` (0 for roots and unknown).
        package var fileKey = IndexColumn<UInt32>()
        package var flags = IndexColumn<UInt16>()
        package var names = IndexColumn<UInt8>()
        var nameCache = IndexNameCache()
        /// Root entries and their absolute paths.
        package var roots: [(id: Int32, path: String)] = []

        package var count: Int { parent.count }
        package var entryLimit = Int(Int32.max)
        package var nameByteLimit = Int(UInt32.max)
        package var capacityExceeded = false
        // Derived from the live child lists; loaded and compacted stores populate these lazily.
        private var unknownChildCounts: [Int32: Int] = [:]
        var databaseRevision: UUID?
        private var deletedEntries = 0

        package func canAppend(entries: Int, nameBytes: Int) -> Bool {
            let maximumEntries = min(max(0, entryLimit), Int(Int32.max))
            let maximumBytes = min(max(0, nameByteLimit), Int(UInt32.max))
            // A later compaction can have a different cache hit rate. It must fit even with no reuse.
            let expandedBytes = names.count + nameCache.reusedBytes
            return entries >= 0 && nameBytes >= 0 && parent.count <= maximumEntries && expandedBytes <= maximumBytes
                && entries <= maximumEntries - parent.count && nameBytes <= maximumBytes - expandedBytes
        }

        // MARK: - Building (inside a write scope)

        package mutating func addRoot(path: String, mtime: UInt32) -> Int32 {
            let bytes = Array(path.utf8)
            guard canAppend(entries: 1, nameBytes: min(bytes.count, Int(UInt16.max))) else {
                capacityExceeded = true
                return -1
            }
            let id = Int32(parent.count)
            append(parent: -1, name: bytes[...], flags: Flag.directory | Flag.unreadDirectory | Flag.unknownAllocation, size: 0, files: 0, mtime: mtime)
            roots.append((id, path))
            return id
        }

        /// Appends `items` (names read from `nameBuffer`) as children of `parentID`; returns their ids in order.
        /// Scans and refreshes classify folder kinds before taking the lock.
        @discardableResult
        package mutating func appendChildren(_ items: [ScannedItem], nameBuffer: UnsafeRawBufferPointer, of parentID: Int32,
                                     folderKinds: [IndexFolderKind]? = nil) -> Range<Int32> {
            let first = Int32(parent.count)
            var bytesNeeded = 0
            for item in items {
                guard item.hasName(in: nameBuffer.count),
                      min(item.nameLength, Int(UInt16.max)) <= nameByteLimit - min(nameByteLimit, bytesNeeded) else {
                    capacityExceeded = true
                    return first..<first
                }
                bytesNeeded += min(item.nameLength, Int(UInt16.max))
            }
            guard parentID >= 0, Int(parentID) < count, isLive(parentID), isDirectory(parentID),
                  folderKinds == nil || folderKinds?.count == items.count,
                  !summarizesFiles(in: parentID) || items.allSatisfy(\.isDirectory),
                  canAppend(entries: items.count, nameBytes: bytesNeeded) else {
                capacityExceeded = true
                return first..<first
            }
            let kinds = folderKinds ?? IndexFolderKind.classify(items, nameBuffer: nameBuffer)
            var inherited = flags[Int(parentID)] & (Flag.hidden | Flag.noise)
            // The insides of apps and similar sealed packages aren't the user's files: keep them out of search.
            if isOpaquePackage(parentID) { inherited |= Flag.noise }
            for (index, item) in items.enumerated() {
                let name = UnsafeRawBufferPointer(rebasing: nameBuffer[item.nameRange])
                var f: UInt16 = inherited
                if item.isDirectory { f |= Flag.directory | Flag.unreadDirectory | Flag.unknownAllocation }
                if item.isMountPoint { f |= Flag.mountPoint }
                if item.isPackage { f |= Flag.package }
                if item.isSymlink { f |= Flag.symlink }
                if item.isHidden { f |= Flag.hidden }
                if kinds[index].isNoise { f |= Flag.noise }
                if kinds[index] == .generated { f |= Flag.generated }
                if item.isDirectory, fileDetail == .searchableFiles,
                   f & Flag.noise != 0 || (item.isPackage && Self.isOpaquePackage(named: String(decoding: name, as: UTF8.self))) {
                    f |= Flag.summarized
                }
                if !item.isDirectory, item.allocatedSize == nil { f |= Flag.unknownAllocation }
                appendRaw(parent: parentID, name: name, flags: f, size: item.isDirectory ? 0 : item.size,
                          files: item.isDirectory ? 0 : 1, mtime: item.mtime, key: item.fileKey,
                          allocated: item.isDirectory ? 0 : max(0, item.allocatedSize ?? 0))
            }
            let last = Int32(parent.count)
            guard first < last else { return first..<last }
            // Link the new children in front of any existing ones.
            for id in first..<(last - 1) { nextSibling[Int(id)] = id + 1 }
            nextSibling[Int(last - 1)] = firstChild[Int(parentID)]
            firstChild[Int(parentID)] = first
            unknownChildCounts.removeValue(forKey: parentID)
            return first..<last
        }

        private mutating func append(parent parentID: Int32, name: ArraySlice<UInt8>, flags f: UInt16, size bytes: Int64, files: UInt32, mtime time: UInt32) {
            name.withUnsafeBytes { appendRaw(parent: parentID, name: $0, flags: f, size: bytes, files: files, mtime: time) }
        }

        private mutating func appendRaw(parent parentID: Int32, name: UnsafeRawBufferPointer, flags f: UInt16, size bytes: Int64, files: UInt32,
                                        mtime time: UInt32, key: UInt32 = 0, allocated diskBytes: Int64 = 0) {
            parent.append(parentID)
            firstChild.append(-1)
            nextSibling.append(-1)
            appendName(UnsafeRawBufferPointer(rebasing: name.prefix(Int(UInt16.max))))
            sizes.append(.init(bytes: bytes, allocated: diskBytes, files: files), directory: f & Flag.directory != 0)
            mtime.append(time)
            fileKey.append(key)
            flags.append(name.contains(where: { $0 >= 0x80 }) ? f | Flag.unicodeName : f)
        }

        mutating func appendName(_ name: UnsafeRawBufferPointer) {
            nameStart.append(nameCache.append(name, to: &names, sharing: fileDetail == .searchableFiles))
            nameLength.append(UInt16(name.count))
        }

        /// Sums file sizes and counts into every folder. Run once after a full scan.
        package mutating func aggregate() {
            unknownChildCounts.removeAll(keepingCapacity: true)
            for i in stride(from: parent.count - 1, through: 0, by: -1) {
                let p = parent[i]
                guard p >= 0, flags[i] & Flag.deleted == 0 else { continue }
                sizes[Int(p)].add(sizes[i])
                flags[Int(p)] |= flags[i] & Flag.unknownAllocation
            }
        }

        /// Folds entries appended since `first` (a refreshed folder's new children and their scanned subtrees) into their
        /// folders' totals, and those totals into every older ancestor.
        package mutating func integrateNew(from first: Int32) {
            guard Int(first) < parent.count else { return }
            var olderParent: Int32 = -1
            var bytesDelta: Int64 = 0
            var filesDelta: Int64 = 0
            var allocatedDelta: Int64 = 0
            var hasUnknown = false
            func flushOlderParent() {
                guard olderParent >= 0 else { return }
                propagateTotals(from: olderParent, bytes: bytesDelta, files: filesDelta, allocatedBytes: allocatedDelta)
                if hasUnknown { refreshAllocationKnown(from: olderParent) }
                bytesDelta = 0; filesDelta = 0; allocatedDelta = 0; hasUnknown = false
            }
            for i in stride(from: parent.count - 1, through: Int(first), by: -1) where flags[i] & Flag.deleted == 0 {
                let p = parent[i]
                if p >= first {
                    sizes[Int(p)].add(sizes[i])
                    if flags[i] & Flag.unknownAllocation != 0 { _ = setAllocationUnknown(true, of: p) }
                } else if p >= 0 {
                    if p != olderParent {
                        flushOlderParent()
                        olderParent = p
                    }
                    let value = sizes[i]
                    bytesDelta = bytesDelta.saturatingAdd(value.bytes)
                    filesDelta = filesDelta.saturatingAdd(Int64(value.files))
                    allocatedDelta = allocatedDelta.saturatingAdd(value.allocated)
                    if flags[i] & Flag.unknownAllocation != 0 { hasUnknown = true }
                }
            }
            flushOlderParent()
        }

        /// Reserves room for `entries` up front. Untouched reserved pages cost no memory, while growing by doubling
        /// would leave every outgrown copy behind in the allocator.
        package mutating func reserve(entries: Int) {
            parent.reserveCapacity(entries)
            firstChild.reserveCapacity(entries)
            nextSibling.reserveCapacity(entries)
            nameStart.reserveCapacity(entries)
            nameLength.reserveCapacity(entries)
            sizes.reserveCapacity(entries)
            mtime.reserveCapacity(entries)
            fileKey.reserveCapacity(entries)
            flags.reserveCapacity(entries)
            names.reserveCapacity(entries * 24)
        }

        /// Files and folders in use on the volumes holding `paths`: an upper bound for how many entries a scan adds.
        package static func estimatedEntries(under paths: [String]) -> Int {
            var volumes: [Int32: Int] = [:]
            for path in paths {
                var info = statfs()
                guard statfs(path, &info) == 0 else { continue }
                let used = info.f_files >= info.f_ffree ? info.f_files - info.f_ffree : 0
                volumes[info.f_fsid.val.0] = Int(min(used, 60_000_000))
            }
            return volumes.values.reduce(100_000) { min(60_000_000, $0 + $1) }
        }

        /// Adds a batched size, file count and allocated byte delta starting at `directory` and walking its ancestors.
        package mutating func propagateTotals(from directory: Int32, bytes: Int64, files: Int64, allocatedBytes: Int64) {
            guard bytes != 0 || files != 0 || allocatedBytes != 0 else { return }
            var p = directory
            while p >= 0 {
                let i = Int(p)
                let current = sizes[i]
                sizes[i] = .init(bytes: current.bytes.saturatingAdd(bytes),
                                 allocated: current.allocated.saturatingAdd(allocatedBytes),
                                 files: UInt32(clamping: Int64(current.files).saturatingAdd(files)))
                p = parent[i]
            }
        }

        /// Flags `id` and everything under it as deleted, unlinks it, and subtracts its totals from its ancestors.
        package mutating func remove(_ id: Int32) {
            guard flags[Int(id)] & Flag.deleted == 0 else { return }
            let value = sizes[Int(id)]
            propagateTotals(from: parent[Int(id)], bytes: -max(0, value.bytes), files: -Int64(value.files),
                            allocatedBytes: -max(0, value.allocated))
            removingAllocationChild(id)
            unlink(id)
            if flags[Int(id)] & Flag.unknownAllocation != 0 { refreshAllocationKnown(from: parent[Int(id)]) }
            var stack: [Int32] = [id]
            while let current = stack.popLast() {
                unknownChildCounts.removeValue(forKey: current)
                if flags[Int(current)] & Flag.deleted == 0 {
                    flags[Int(current)] |= Flag.deleted
                    deletedEntries += 1
                }
                var child = firstChild[Int(current)]
                while child >= 0 {
                    stack.append(child)
                    child = nextSibling[Int(child)]
                }
            }
        }

        /// Earlier indexes could tombstone a configured root when its path disappeared.
        /// Its former descendants are already retired. Keep every other ID and restore the
        /// root as an empty placeholder for the worker to verify against disk.
        mutating func restoreDeletedRoots() -> Bool {
            var restored = false
            for root in roots where !isLive(root.id) {
                let i = Int(root.id)
                firstChild[i] = -1
                sizes[i] = .init(bytes: 0, allocated: 0, files: 0)
                flags[i] = Flag.directory | Flag.unreadDirectory | Flag.unknownAllocation
                unknownChildCounts.removeValue(forKey: root.id)
                deletedEntries -= 1
                restored = true
            }
            return restored
        }

        /// Entries flagged deleted (they stay until `compacted()`).
        package func deletedCount() -> Int { deletedEntries }

        package mutating func recountDeletedEntries() {
            deletedEntries = flags.withUnsafeBufferPointer { flags in
                flags.reduce(0) { $0 + ($1 & Flag.deleted != 0 ? 1 : 0) }
            }
        }

        /// Searches can still hold the old store. Publish the new columns and row IDs together.
        package func compacted() -> IndexStore { compacted(checkCancellation: {}).store }

        func compacted(checkCancellation: () throws -> Void) rethrows -> (store: IndexStore, mapping: IndexCompaction) {
            let packing = try IndexCompaction(self, summarizing: false, checkCancellation: checkCancellation)
            let fresh = try packing.packed(self, checkCancellation: checkCancellation)
            return (IndexStore(storage: consume fresh), packing)
        }

        /// Only for a validated, unpublished full index. A change of policy needs a new base even for empty folders.
        mutating func summarizeUnsearchableFiles(checkCancellation: () throws -> Void) rethrows -> IndexCompaction? {
            guard fileDetail == .allFiles else { return nil }
            let packing = try IndexCompaction(self, summarizing: true, checkCancellation: checkCancellation)
            self = try packing.packed(self, checkCancellation: checkCancellation)
            return packing
        }

        /// Removes several children of one folder with a single pass over its child list (removing them one by one
        /// walks the list each time: deleting 60k files in one folder took over a second under the write lock).
        package mutating func removeChildren(_ ids: [Int32], of parentID: Int32) {
            guard !ids.isEmpty else { return }
            var goneList: [Int32] = []
            var goneSet: Set<Int32>?
            if ids.count <= 8 {
                goneList.reserveCapacity(ids.count)
                for id in ids where flags[Int(id)] & Flag.deleted == 0 && parent[Int(id)] == parentID {
                    if !goneList.contains(id) { goneList.append(id) }
                }
                guard !goneList.isEmpty else { return }
            } else {
                let set = Set(ids.filter { flags[Int($0)] & Flag.deleted == 0 && parent[Int($0)] == parentID })
                guard !set.isEmpty else { return }
                goneSet = set
            }
            var bytesDelta: Int64 = 0
            var filesDelta: Int64 = 0
            var allocatedDelta: Int64 = 0
            func retire(_ id: Int32) {
                removingAllocationChild(id)
                let value = sizes[Int(id)]
                bytesDelta = bytesDelta.saturatingAdd(-max(0, value.bytes))
                filesDelta = filesDelta.saturatingAdd(-Int64(value.files))
                allocatedDelta = allocatedDelta.saturatingAdd(-max(0, value.allocated))
                var stack: [Int32] = [id]
                while let current = stack.popLast() {
                    unknownChildCounts.removeValue(forKey: current)
                    if flags[Int(current)] & Flag.deleted == 0 {
                        flags[Int(current)] |= Flag.deleted
                        deletedEntries += 1
                    }
                    var child = firstChild[Int(current)]
                    while child >= 0 {
                        stack.append(child)
                        child = nextSibling[Int(child)]
                    }
                }
            }
            if let goneSet {
                for id in goneSet { retire(id) }
            } else {
                for id in goneList { retire(id) }
            }
            propagateTotals(from: parentID, bytes: bytesDelta, files: filesDelta, allocatedBytes: allocatedDelta)
            var head: Int32 = -1, tail: Int32 = -1
            var child = firstChild[Int(parentID)]
            while child >= 0 {
                let next = nextSibling[Int(child)]
                let isGone = goneSet?.contains(child) ?? goneList.contains(child)
                if !isGone {
                    if tail < 0 { head = child } else { nextSibling[Int(tail)] = child }
                    tail = child
                }
                child = next
            }
            if tail >= 0 { nextSibling[Int(tail)] = -1 }
            firstChild[Int(parentID)] = head
            refreshAllocationKnown(from: parentID)
        }

        package func allocatedSize(_ id: Int32) -> Int64? {
            flags[Int(id)] & Flag.unknownAllocation == 0 ? sizes[Int(id)].allocated : nil
        }

        package mutating func finishedAllocationRead(of directory: Int32) -> Bool {
            let wasUnknown = allocatedSize(directory) == nil
            flags[Int(directory)] &= ~Flag.unreadDirectory
            refreshAllocationKnown(from: directory)
            return wasUnknown != (allocatedSize(directory) == nil)
        }

        /// Updates a file child's size, allocation and date, accumulating parent deltas so a folder reconcile walks
        /// its ancestor chain once rather than per modified file.
        package mutating func updateFile(_ id: Int32, size newSize: Int64, allocatedSize newAllocated: Int64?, mtime newMtime: UInt32,
                                         bytesDelta: inout Int64, allocatedDelta: inout Int64, unknownChanged: inout Bool) {
            let i = Int(id)
            let previous = sizes[i]
            let next = IndexSizes.Value(bytes: max(0, newSize), allocated: max(0, newAllocated ?? 0), files: 1)
            bytesDelta = bytesDelta.saturatingAdd(next.bytes - max(0, previous.bytes))
            allocatedDelta = allocatedDelta.saturatingAdd(next.allocated - max(0, previous.allocated))
            sizes[i] = next
            mtime[i] = newMtime
            if setAllocationUnknown(newAllocated == nil, of: id) { unknownChanged = true }
        }

        // A repair can visit millions of tiny folders. Count a short, fully known child
        // list directly. Wide or incomplete lists keep the incremental count for later edits.
        private static let minimumChildrenToCache = 16

        private mutating func unknownChildren(of directory: Int32) -> Int {
            if let count = unknownChildCounts[directory] { return count }
            var children = 0
            var unknown = 0
            var child = firstChild[Int(directory)]
            while child >= 0 {
                children += 1
                if flags[Int(child)] & Flag.unknownAllocation != 0 { unknown += 1 }
                child = nextSibling[Int(child)]
            }
            if unknown > 0 || children >= Self.minimumChildrenToCache { unknownChildCounts[directory] = unknown }
            return unknown
        }

        private mutating func removingAllocationChild(_ id: Int32) {
            let p = parent[Int(id)]
            if flags[Int(id)] & Flag.unknownAllocation != 0, let count = unknownChildCounts[p] {
                unknownChildCounts[p] = count - 1
            }
        }

        private mutating func setAllocationUnknown(_ unknown: Bool, of id: Int32) -> Bool {
            let i = Int(id)
            guard unknown != (flags[i] & Flag.unknownAllocation != 0) else { return false }
            let p = parent[i]
            if let count = unknownChildCounts[p] { unknownChildCounts[p] = count + (unknown ? 1 : -1) }
            if unknown { flags[i] |= Flag.unknownAllocation }
            else { flags[i] &= ~Flag.unknownAllocation }
            return true
        }

        package mutating func refreshAllocationKnown(from id: Int32) {
            var current = id
            while current >= 0 {
                let i = Int(current)
                let unknown = flags[i] & (Flag.unreadDirectory | Flag.unknownDirectAllocation) != 0
                    || unknownChildren(of: current) != 0
                guard setAllocationUnknown(unknown, of: current) else { return }
                current = parent[i]
            }
        }

        private mutating func unlink(_ id: Int32) {
            let p = parent[Int(id)]
            guard p >= 0 else { return }
            if firstChild[Int(p)] == id {
                firstChild[Int(p)] = nextSibling[Int(id)]
                return
            }
            var previous = firstChild[Int(p)]
            while previous >= 0 {
                let next = nextSibling[Int(previous)]
                if next == id {
                    nextSibling[Int(previous)] = nextSibling[Int(id)]
                    return
                }
                previous = next
            }
        }

        // MARK: - Reading (inside a read or write scope)

        package func isLive(_ id: Int32) -> Bool { flags[Int(id)] & Flag.deleted == 0 }
        package func isDirectory(_ id: Int32) -> Bool { flags[Int(id)] & Flag.directory != 0 }
        package func isHiddenOrNoise(_ id: Int32) -> Bool { flags[Int(id)] & (Flag.noise | Flag.hidden) != 0 }
        package func isNoise(_ id: Int32) -> Bool { flags[Int(id)] & Flag.noise != 0 }
        package func summarizesFiles(in id: Int32) -> Bool { flags[Int(id)] & Flag.summarized != 0 }

        package func name(_ id: Int32) -> String {
            let start = Int(nameStart[Int(id)])
            let length = Int(nameLength[Int(id)])
            return names.withUnsafeBufferPointer { String(decoding: UnsafeBufferPointer(rebasing: $0[start..<(start + length)]), as: UTF8.self) }
        }

        package func path(of id: Int32) -> String {
            var chain: [Int32] = []
            var current = id
            while current >= 0 {
                chain.append(current)
                current = parent[Int(current)]
            }
            guard let root = chain.popLast() else { return "" }
            var path = name(root)
            for component in chain.reversed() {
                if !path.hasSuffix("/") { path += "/" }
                path += name(component)
            }
            return path
        }

        package func forEachChild(of id: Int32, _ visit: (Int32) -> Void) {
            var child = firstChild[Int(id)]
            while child >= 0 {
                visit(child)
                child = nextSibling[Int(child)]
            }
        }

        package func children(of id: Int32) -> [Int32] {
            var result: [Int32] = []
            forEachChild(of: id) { result.append($0) }
            return result
        }

        /// Matches listed UTF-8 names against a folder's live children without allocating per-child `String`s.
        package struct ChildLookup {
            private var selected: [String: Int32]?
            private var ids: [Int32] = []
            private var slots: [Int32] = []
            private var mask = 0
            private var unicodeRemaining = 0
            private var fallback: [String: [Int]]?
            private var asciiFallbackIncluded = false
            package private(set) var fallbackBuilds = 0

            fileprivate init(selected: [String: Int32]) {
                self.selected = selected
            }

            fileprivate init(of parentID: Int32, in store: borrowing Storage) {
                var child = store.firstChild[Int(parentID)]
                while child >= 0 {
                    ids.append(child)
                    if store.flags[Int(child)] & Flag.unicodeName != 0 { unicodeRemaining += 1 }
                    child = store.nextSibling[Int(child)]
                }
                guard !ids.isEmpty else { return }
                var capacity = 8
                let needed = max(8, ids.count * 2)
                while capacity < needed { capacity <<= 1 }
                mask = capacity - 1
                slots = [Int32](repeating: -1, count: capacity)
                store.names.withUnsafeBufferPointer { buffer in
                    guard let base = buffer.baseAddress else { return }
                    for (index, id) in ids.enumerated() {
                        let start = Int(store.nameStart[Int(id)])
                        let length = Int(store.nameLength[Int(id)])
                        var hash: UInt64 = 0xcbf29ce484222325
                        for offset in start..<(start + length) {
                            hash ^= UInt64(base[offset])
                            hash &*= 0x100000001b3
                        }
                        var slot = Int(truncatingIfNeeded: hash) & mask
                        while slots[slot] >= 0 { slot = (slot + 1) & mask }
                        slots[slot] = Int32(index)
                    }
                }
            }

            package subscript(_ name: String) -> Int32? {
                selected?[name]
            }

            package mutating func removeValue(in listingNames: [UInt8], offset: Int, length: Int,
                                              from store: borrowing Storage) -> Int32? {
                if selected != nil {
                    let key = String(decoding: listingNames[offset..<(offset + length)], as: UTF8.self)
                    return selected?.removeValue(forKey: key)
                }
                guard !ids.isEmpty else { return nil }
                var hash: UInt64 = 0xcbf29ce484222325
                var hasNonASCII = false
                let end = offset + length
                let matchedByBytes: Int32? = listingNames.withUnsafeBufferPointer { buffer in
                    guard let base = buffer.baseAddress, offset >= 0, end <= buffer.count else { return nil }
                    for i in offset..<end {
                        let byte = base[i]
                        if byte >= 0x80 { hasNonASCII = true }
                        hash ^= UInt64(byte)
                        hash &*= 0x100000001b3
                    }
                    var slot = Int(truncatingIfNeeded: hash) & mask
                    while true {
                        let index = slots[slot]
                        if index < 0 { break }
                        let child = ids[Int(index)]
                        if child >= 0, store.nameEquals(child, base + offset, length: length) {
                            ids[Int(index)] = -1
                            if store.flags[Int(child)] & Flag.unicodeName != 0 { unicodeRemaining -= 1 }
                            return child
                        }
                        slot = (slot + 1) & mask
                    }
                    return nil
                }
                if let matchedByBytes { return matchedByBytes }
                guard hasNonASCII || unicodeRemaining > 0 else { return nil }
                if fallback == nil {
                    fallbackBuilds += 1
                    var map: [String: [Int]] = [:]
                    let includeASCII = hasNonASCII
                    for index in ids.indices {
                        let child = ids[index]
                        guard child >= 0 else { continue }
                        let isUnicode = store.flags[Int(child)] & Flag.unicodeName != 0
                        guard isUnicode || includeASCII else { continue }
                        map[store.name(child), default: []].append(index)
                    }
                    fallback = map
                    asciiFallbackIncluded = includeASCII
                } else if hasNonASCII, !asciiFallbackIncluded {
                    for index in ids.indices {
                        let child = ids[index]
                        guard child >= 0, store.flags[Int(child)] & Flag.unicodeName == 0 else { continue }
                        fallback?[store.name(child), default: []].append(index)
                    }
                    asciiFallbackIncluded = true
                }
                let target = String(decoding: listingNames[offset..<end], as: UTF8.self)
                guard var candidates = fallback?[target] else { return nil }
                while !candidates.isEmpty {
                    let index = candidates.removeFirst()
                    let child = ids[index]
                    guard child >= 0 else { continue }
                    ids[index] = -1
                    if store.flags[Int(child)] & Flag.unicodeName != 0 { unicodeRemaining -= 1 }
                    fallback?[target] = candidates.isEmpty ? nil : candidates
                    return child
                }
                fallback?[target] = nil
                return nil
            }

            package func appendRemaining(to removals: inout [Int32]) {
                if let selected {
                    removals.append(contentsOf: selected.values)
                } else {
                    for id in ids where id >= 0 { removals.append(id) }
                }
            }
        }

        /// Live children of `id` keyed by name, or only those in `selectedNames` without allocating sibling strings.
        package func children(of id: Int32, matching selectedNames: Set<String>?) -> ChildLookup {
            guard let selectedNames else {
                return ChildLookup(of: id, in: self)
            }
            var existing: [String: Int32] = [:]
            guard !selectedNames.isEmpty else { return ChildLookup(selected: existing) }
            existing.reserveCapacity(selectedNames.count)
            let wanted = selectedNames.map { (name: $0, bytes: Array($0.utf8)) }
            let hasNonASCII = wanted.contains { $0.bytes.contains { $0 >= 0x80 } }
            var child = firstChild[Int(id)]
            while child >= 0 {
                if let match = wanted.first(where: { nameEquals(child, $0.bytes) }) {
                    existing[match.name] = child
                } else if flags[Int(child)] & Flag.unicodeName != 0 || hasNonASCII {
                    let childName = name(child)
                    if selectedNames.contains(childName) { existing[childName] = child }
                }
                child = nextSibling[Int(child)]
            }
            return ChildLookup(selected: existing)
        }

        /// Whether any directory child of `id` has a name in `selectedNames`, without allocating sibling strings.
        package func hasDirectoryChild(in id: Int32, matching selectedNames: Set<String>) -> Bool {
            guard !selectedNames.isEmpty else { return false }
            let wanted = selectedNames.map { Array($0.utf8) }
            let hasNonASCII = wanted.contains { $0.contains { $0 >= 0x80 } }
            var child = firstChild[Int(id)]
            while child >= 0 {
                if isDirectory(child) {
                    if wanted.contains(where: { nameEquals(child, $0) })
                        || ((flags[Int(child)] & Flag.unicodeName != 0 || hasNonASCII) && selectedNames.contains(name(child))) {
                        return true
                    }
                }
                child = nextSibling[Int(child)]
            }
            return false
        }

        /// Scope bars use the short macOS spelling. Worker roots can use /private/var instead.
        package func lookupScope(_ path: String) -> Int32? {
            if let id = lookup(path) { return id }
            // A direct scan can own the short path while a worker owns the system spelling.
            let short = PathSpelling.short(path)
            let other = short == path ? PathSpelling.system(path) : short
            return other == path ? nil : lookup(other)
        }

        /// The live entry at an absolute path, walking down from the root that contains it.
        package func lookup(_ path: String) -> Int32? {
            guard let root = roots.first(where: { Self.isInside(path, root: $0.path) }) else { return nil }
            var current = root.id
            guard isLive(current) else { return nil }
            for component in path.dropFirst(root.path.count).split(separator: "/") {
                guard let child = child(of: current, named: component) else { return nil }
                current = child
            }
            return current
        }

        private static func isInside(_ path: String, root: String) -> Bool {
            if path == root { return true }
            let p = path.utf8
            if root == "/" { return p.count > 1 && p.first == UInt8(ascii: "/") }
            let r = root.utf8
            return p.count > r.count
                && p[p.index(p.startIndex, offsetBy: r.count)] == UInt8(ascii: "/")
                && p.starts(with: r)
        }

        private func child(of id: Int32, named component: Substring) -> Int32? {
            let wanted = Array(component.utf8)
            var child = firstChild[Int(id)]
            while child >= 0 {
                if nameEquals(child, wanted) { return child }
                child = nextSibling[Int(child)]
            }
            // Names can differ only in Unicode normalization (NFC typed vs NFD on disk), or only in case (the usual disk
            // ignores it, so "~/documents" is "~/Documents").
            let target = String(component)
            if wanted.contains(where: { $0 >= 0x80 }) {
                child = firstChild[Int(id)]
                while child >= 0 {
                    if name(child) == target { return child }
                    child = nextSibling[Int(child)]
                }
            }
            child = firstChild[Int(id)]
            while child >= 0 {
                if name(child).caseInsensitiveCompare(target) == .orderedSame { return child }
                child = nextSibling[Int(child)]
            }
            return nil
        }

        package func nameEquals(_ id: Int32, _ bytes: [UInt8]) -> Bool {
            bytes.withUnsafeBufferPointer { wanted in
                guard let wantedBase = wanted.baseAddress else { return nameLength[Int(id)] == 0 && bytes.isEmpty }
                return nameEquals(id, wantedBase, length: bytes.count)
            }
        }

        package func nameEquals(_ id: Int32, _ wantedBase: UnsafePointer<UInt8>, length: Int) -> Bool {
            let storedLength = Int(nameLength[Int(id)])
            guard storedLength == length else { return false }
            guard storedLength > 0 else { return true }
            let start = Int(nameStart[Int(id)])
            return names.withUnsafeBufferPointer { buffer in
                guard let base = buffer.baseAddress else { return false }
                return memcmp(base + start, wantedBase, storedLength) == 0
            }
        }

        /// Raw views of the columns for hot loops; valid only inside `body` while the caller holds the lock.
        package struct Columns: @unchecked Sendable {
            package let parent: UnsafeBufferPointer<Int32>
            package let nameStart: UnsafeBufferPointer<UInt32>
            package let nameLength: UnsafeBufferPointer<UInt16>
            let size: IndexSizes.ByteCounts
            package let mtime: UnsafeBufferPointer<UInt32>
            package let flags: UnsafeBufferPointer<UInt16>
            package let names: UnsafeBufferPointer<UInt8>

            @inline(__always)
            package func name(_ i: Int) -> UnsafeBufferPointer<UInt8> {
                let start = Int(nameStart[i])
                return UnsafeBufferPointer(rebasing: names[start..<(start + Int(nameLength[i]))])
            }
        }

        package func withColumns<T>(_ body: (Columns) throws -> T) rethrows -> T {
            try parent.withUnsafeBufferPointer { parent in
                try nameStart.withUnsafeBufferPointer { nameStart in
                    try nameLength.withUnsafeBufferPointer { nameLength in
                        try sizes.withByteCounts { size in
                            try mtime.withUnsafeBufferPointer { mtime in
                                try flags.withUnsafeBufferPointer { flags in
                                    try names.withUnsafeBufferPointer { names in
                                        try body(Columns(parent: parent, nameStart: nameStart, nameLength: nameLength, size: size,
                                                         mtime: mtime, flags: flags, names: names))
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        /// Packages whose contents are implementation details (apps, frameworks, libraries), unlike project and asset
        /// packages (.xcodeproj, .playground, .xcassets…) whose contents are the user's own files.
        private static let opaquePackageExtensions: Set<String> = [
            "app", "framework", "plugin", "kext", "appex", "xpc", "qlgenerator", "mdimporter", "prefpane", "saver",
            "photoslibrary", "musiclibrary", "tvlibrary", "imovielibrary", "fcpbundle", "logicx", "band", "pages",
            "numbers", "key", "dsym", "xcarchive", "wdgt", "systemextension", "driver",
        ]

        package func isOpaquePackage(_ id: Int32) -> Bool {
            flags[Int(id)] & Flag.package != 0 && Self.isOpaquePackage(named: name(id))
        }

        static func isOpaquePackage(named name: String) -> Bool {
            guard let dot = name.lastIndex(of: ".") else { return false }
            return opaquePackageExtensions.contains(name[name.index(after: dot)...].lowercased())
        }
    }
}
