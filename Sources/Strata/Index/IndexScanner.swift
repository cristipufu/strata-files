import Foundation
import StrataSupport
import os
import StrataModel

/// Reads directories with `getattrlistbulk`, which returns names, types, sizes and dates for a whole batch of entries
/// in one system call: several times faster than `readdir` + `lstat` per file.
nonisolated package enum BulkDirectoryReader {
    /// A regular file's metadata needs no sibling listing. Directories, links and multiply linked files use the
    /// complete listing so replacements, descendants and other names of the same file remain consistent.
    package static func readItem(_ path: String, items: inout [ScannedItem], names: inout [UInt8]) -> Int32 {
        var info = stat()
        guard lstat(path, &info) == 0 else { return errno == ENOENT ? missingItemStatus(path) : errno }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { return ENOTSUP }
        let name = Array(IndexRefresh.splitPath(path).name.utf8)
        guard !name.isEmpty else { return EINVAL }
        items.append(ScannedItem(nameOffset: names.count, nameLength: name.count,
            isDirectory: false, isPackage: false, isSymlink: false,
            isHidden: name[0] == 46 || info.st_flags & UInt32(UF_HIDDEN) != 0, isMountPoint: false,
            size: max(0, info.st_size), mtime: UInt32(clamping: info.st_mtimespec.tv_sec),
            fileKey: UInt32(truncatingIfNeeded: info.st_ino ^ (info.st_ino >> 32)),
            allocatedSize: FootprintReader.allocatedBytes(blocks: info.st_blocks)))
        names.append(contentsOf: name)
        return 0
    }

    /// ENOENT means only this child is missing. A missing or redirected parent needs a complete directory refresh.
    private static func missingItemStatus(_ path: String) -> Int32 {
        var parent = stat()
        guard lstat(IndexRefresh.splitPath(path).parent, &parent) == 0,
              parent.st_mode & S_IFMT == S_IFDIR else { return ENOTSUP }
        return ENOENT
    }

    private static let packageExtensions: Set<String> = [
        "app", "bundle", "framework", "plugin", "kext", "appex", "xpc", "qlgenerator", "mdimporter", "prefPane",
        "xcodeproj", "xcworkspace", "playground", "photoslibrary", "musiclibrary", "tvlibrary", "rtfd", "pages",
        "numbers", "key", "scriptd", "lpdf", "nib", "xcassets", "car", "icon", "iconset", "pkg", "mpkg", "band",
        "logicx", "fcpbundle", "imovielibrary", "dSYM", "xcarchive", "docset", "safariextz", "wdgt", "saver", "theater",
    ]

    /// Lists `path`, appending entries to `items` and their names to `names`. Returns `errno` on failure, and
    /// `ECANCELED` when `shouldStop` says so between batches (a folder with a huge number of entries, or a slow disk,
    /// mustn't hold up quitting).
    package static func read(_ path: String, items: inout [ScannedItem], names: inout [UInt8], buffer: UnsafeMutableRawBufferPointer,
                     shouldStop: () -> Bool = { false }) -> Int32 {
        list(path, openFlags: 0, items: &items, names: &names, buffer: buffer, shouldStop: shouldStop)
    }

    /// The persistent index watches resolved roots. A directory can turn into a link between
    /// checking its parent and opening it, including while a repair is stopped for quit.
    package static func readIndexedDirectory(_ path: String, items: inout [ScannedItem], names: inout [UInt8],
                                             buffer: UnsafeMutableRawBufferPointer, shouldStop: () -> Bool) -> Int32 {
        list(path, openFlags: O_NOFOLLOW_ANY, items: &items, names: &names, buffer: buffer, shouldStop: shouldStop)
    }

    private static func list(_ path: String, openFlags: Int32, items: inout [ScannedItem], names: inout [UInt8],
                             buffer: UnsafeMutableRawBufferPointer, shouldStop: () -> Bool) -> Int32 {
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | openFlags)
        guard fd >= 0 else { return errno }
        defer { close(fd) }

        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS) | attrgroup_t(ATTR_CMN_NAME) | attrgroup_t(ATTR_CMN_ERROR)
            | attrgroup_t(ATTR_CMN_OBJTYPE) | attrgroup_t(ATTR_CMN_MODTIME) | attrgroup_t(ATTR_CMN_FLAGS)
            | attrgroup_t(ATTR_CMN_FILEID)
        request.dirattr = attrgroup_t(ATTR_DIR_MOUNTSTATUS)
        request.fileattr = attrgroup_t(ATTR_FILE_ALLOCSIZE) | attrgroup_t(ATTR_FILE_DATALENGTH)

        while true {
            if shouldStop() { return ECANCELED }
            guard let base = buffer.baseAddress else { return EINVAL }
            let count = getattrlistbulk(fd, &request, base, buffer.count, 0)
            if count < 0 { return errno }
            if count == 0 { return 0 }
            let error = parse(UnsafeRawBufferPointer(buffer), count: count, items: &items, names: &names)
            if error != 0 { return error }
        }
    }

    /// Validate every record and reference before loading from the kernel buffer. Network filesystems must not
    /// turn a zero record length into a non-progressing walk or a relative name reference into an out-of-bounds read.
    package static func parse(_ buffer: UnsafeRawBufferPointer, count: Int32, items: inout [ScannedItem], names: inout [UInt8]) -> Int32 {
        var offset = 0
        for _ in 0..<max(0, count) {
            guard offset <= buffer.count - 4 else { return EIO }
            let length = Int(buffer.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
            guard length >= 4 + MemoryLayout<attribute_set_t>.size, length <= buffer.count - offset else { return EIO }
            let end = offset + length
            var field = offset + 4
            func read<T>(_ type: T.Type) -> T? {
                guard MemoryLayout<T>.size <= end - field else { return nil }
                defer { field += MemoryLayout<T>.size }
                return buffer.loadUnaligned(fromByteOffset: field, as: type)
            }
            guard let returned = read(attribute_set_t.self) else { return EIO }
            defer { offset = end }
            if returned.commonattr & attrgroup_t(ATTR_CMN_ERROR) != 0 {
                guard let error = read(UInt32.self) else { return EIO }
                if error != 0 { continue }
            }
            guard returned.commonattr & attrgroup_t(ATTR_CMN_NAME) != 0 else { continue }
            let referenceOffset = field
            guard let reference = read(attrreference_t.self) else { return EIO }
            let start = referenceOffset + Int(reference.attr_dataoffset), nameLength = Int(reference.attr_length)
            guard start >= offset, start <= end, nameLength > 0, nameLength <= end - start,
                  buffer[start + nameLength - 1] == 0 else { return EIO }
            var type: UInt32 = 0, mtime: UInt32 = 0, bsdFlags: UInt32 = 0, fileKey: UInt32 = 0, mount: UInt32 = 0
            var size: Int64 = 0
            var allocated: Int64?
            if returned.commonattr & attrgroup_t(ATTR_CMN_OBJTYPE) != 0 {
                guard let value = read(UInt32.self) else { return EIO }; type = value
            }
            if returned.commonattr & attrgroup_t(ATTR_CMN_MODTIME) != 0 {
                guard let value = read(timespec.self) else { return EIO }; mtime = UInt32(clamping: value.tv_sec)
            }
            if returned.commonattr & attrgroup_t(ATTR_CMN_FLAGS) != 0 {
                guard let value = read(UInt32.self) else { return EIO }; bsdFlags = value
            }
            if returned.commonattr & attrgroup_t(ATTR_CMN_FILEID) != 0 {
                guard let value = read(UInt64.self) else { return EIO }; fileKey = UInt32(truncatingIfNeeded: value ^ (value >> 32))
            }
            if returned.dirattr & attrgroup_t(ATTR_DIR_MOUNTSTATUS) != 0 {
                guard let value = read(UInt32.self) else { return EIO }; mount = value
            }
            if returned.fileattr & attrgroup_t(ATTR_FILE_ALLOCSIZE) != 0 {
                guard let value = read(Int64.self), value >= 0 else { return EIO }; allocated = value
            }
            if returned.fileattr & attrgroup_t(ATTR_FILE_DATALENGTH) != 0 {
                guard let value = read(Int64.self) else { return EIO }; size = max(0, value)
            }
            guard start >= field else { return EIO }
            let nameBytes = UnsafeRawBufferPointer(rebasing: buffer[start..<(start + nameLength - 1)])
            guard !nameBytes.isEmpty, !nameBytes.contains(0), !nameBytes.contains(47) else { return EIO }
            let directory = type == UInt32(VDIR.rawValue)
            items.append(ScannedItem(nameOffset: names.count, nameLength: nameBytes.count, isDirectory: directory,
                                     isPackage: directory && isPackageName(nameBytes), isSymlink: type == UInt32(VLNK.rawValue),
                                     isHidden: nameBytes[0] == 46 || bsdFlags & UInt32(UF_HIDDEN) != 0,
                                     isMountPoint: mount & UInt32(DIR_MNTSTATUS_MNTPOINT) != 0,
                                     size: size, mtime: mtime, fileKey: fileKey, allocatedSize: allocated))
            names.append(contentsOf: nameBytes)
        }
        return 0
    }

    private static func isPackageName(_ name: UnsafeRawBufferPointer) -> Bool {
        guard let dot = name.lastIndex(of: UInt8(ascii: ".")), dot > 0, dot < name.count - 1 else { return false }
        let ext = String(decoding: UnsafeRawBufferPointer(rebasing: name[(dot + 1)...]), as: UTF8.self)
        return packageExtensions.contains(ext)
    }

    /// Reusable 256 KB kernel buffer for `getattrlistbulk` worker threads.
    package struct ReadBuffer: @unchecked Sendable {
        package let raw: UnsafeMutableRawBufferPointer

        package init(byteCount: Int = 256 * 1024) {
            raw = .allocate(byteCount: byteCount, alignment: 16)
        }

        package func deallocate() {
            raw.deallocate()
        }

    }

    /// Runs `workers` parallel reader closures, preserving the caller's priority when `qos` is `nil` or enforcing `qos`.
    package static func runParallel(workers: Int, qos: DispatchQoS? = nil, body: @escaping @Sendable (Int) -> Void) {
        let count = max(1, workers)
        guard let qos else {
            DispatchQueue.concurrentPerform(iterations: count, execute: body)
            return
        }
        let group = DispatchGroup()
        startParallel(workers: count, qos: qos, group: group, body: body)
        group.wait()
    }

    /// Starts `workers` parallel reader closures asynchronously on `group`, enforcing `qos` on every worker thread.
    package static func startParallel(workers: Int, qos: DispatchQoS = .default, group: DispatchGroup,
                                      body: @escaping @Sendable (Int) -> Void) {
        let count = max(1, workers)
        let queue = DispatchQueue.global(qos: qos.qosClass)
        for workerIndex in 0..<count {
            group.enter()
            queue.async(qos: qos, flags: .enforceQoS) {
                defer { group.leave() }
                body(workerIndex)
            }
        }
    }
}

/// Walks directory trees in parallel and records the entries kept by an `IndexStore`.
nonisolated package final class IndexScanner: @unchecked Sendable {
    private struct Job {
        let id: Int32
        let path: String
        let summarizing: Bool
    }

    private let store: IndexStore
    private let excluded: IndexExcludedFolders
    private let noiseFolders: Set<String>
    /// What gives up on a folder that stops answering, for the index. Without it a folder is read where the scan runs.
    private let reads: IndexFolderReads?
    private let shouldStop: @Sendable () -> Bool
    private let condition = NSCondition()
    private let cancelledState = OSAllocatedUnfairLock(initialState: false)
    private var jobs: [Job] = []
    private var active = 0
    private var cancelled = false
    private var scanned = 0

    /// Items scanned so far (read from the progress timer on another thread, so under the lock).
    package var scannedCount: Int {
        condition.lock()
        defer { condition.unlock() }
        return scanned
    }

    /// - Parameters:
    ///   - excluded: absolute paths not to descend into (they still appear as entries).
    ///   - noiseFolders: absolute paths whose subtree is kept out of default search results.
    package init(store: IndexStore, excluded: Set<String>, noiseFolders: Set<String>, reads: IndexFolderReads? = nil,
                 shouldStop: @escaping @Sendable () -> Bool = { false }) {
        self.store = store
        self.excluded = IndexExcludedFolders(excluded)
        self.noiseFolders = noiseFolders
        self.reads = reads
        self.shouldStop = shouldStop
    }

    package func cancel() {
        let first = cancelledState.withLock { state -> Bool in
            guard !state else { return false }
            state = true
            return true
        }
        guard first else { return }
        condition.lock()
        cancelled = true
        condition.broadcast()
        condition.unlock()
    }

    package var isCancelled: Bool {
        if cancelledState.withLock({ $0 }) { return true }
        guard shouldStop() else { return false }
        cancel()
        return true
    }

    private static let batchLimit = 32

    private struct ScannedFolder {
        let id: Int32
        let error: Int32
        let listing: IndexFolderListing
        let folders: [(offset: Int, path: String, noise: Bool)]
    }

    /// Scans each folder's subtree (the folder itself must already be in the store). Blocks until done.
    package func scan(_ folders: [(id: Int32, path: String)], threads: Int = IndexScanner.performanceCores,
                      qos: DispatchQoS? = nil) {
        let workerCount = max(1, threads)
        guard !cancelledState.withLock({ $0 }) else { return }
        guard let initial = initialJobs(for: folders) else { cancel(); return }
        condition.withLock { jobs.append(contentsOf: initial) }
        defer { releaseJobStorage() }
        guard let qos else {
            DispatchQueue.concurrentPerform(iterations: workerCount) { _ in work(threads: workerCount) }
            return
        }
        BulkDirectoryReader.runParallel(workers: workerCount, qos: qos) { _ in self.work(threads: workerCount) }
    }

    /// A failed root append returns a negative ID. Validate the entire input before reading
    /// any path or using an ID as a column offset.
    private func initialJobs(for folders: [(id: Int32, path: String)]) -> [Job]? {
        store.read { storage in
            var result: [Job] = []
            for folder in folders {
                let id = folder.id
                guard id >= 0, Int(id) < storage.count, storage.isLive(id), storage.isDirectory(id) else { return nil }
                result.append(Job(id: id, path: folder.path, summarizing: storage.summarizesFiles(in: id)))
            }
            return result
        }
    }

    /// The caller can cache a finished scan. Release the queue's high-water capacity and
    /// any cancelled paths on the scanning thread, outside the progress lock.
    private func releaseJobStorage() {
        var discarded: [Job] = []
        condition.withLock {
            if active == 0, cancelled || jobs.isEmpty { swap(&jobs, &discarded) }
        }
    }

    /// How many threads should read `path`'s volume. Measured on a 10+4-core Mac: a writable volume peaked at one
    /// thread per performance core (402k items/s with 10 threads, 357k with 16, where they mostly wait on each other in
    /// the kernel's path lookups); the sealed, read-only system volume peaked at 3 (252k items/s, against 48k with 16).
    package static func threadCount(for path: String) -> Int {
        var info = statfs()
        if statfs(path, &info) == 0, info.f_flags & UInt32(MNT_RDONLY) != 0 { return min(3, performanceCores) }
        return performanceCores
    }

    /// Background maintenance shares the machine with the work generating the events.
    static let maintenanceReaders = min(2, performanceCores)

    /// Performance cores (all cores on Macs that don't tell them apart).
    package static let performanceCores: Int = {
        var count: Int32 = 0
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("hw.perflevel0.physicalcpu", &count, &size, nil, 0) == 0, count > 0 { return Int(count) }
        return ProcessInfo.processInfo.activeProcessorCount
    }()

    private func work(threads: Int) {
        // The caller's stop callback runs at the requested scan priority, even before the first read.
        guard !isCancelled else { return }
        // The index's folders are read on the reader's threads, into their buffers: only another scan reads here.
        let buffer = reads == nil ? BulkDirectoryReader.ReadBuffer() : nil
        defer { buffer?.deallocate() }
        var batchResults: [ScannedFolder] = []
        batchResults.reserveCapacity(Self.batchLimit)

        while true {
            let batch = nextJobs(threads: threads)
            guard !batch.isEmpty else { break }
            let listings = read(batch, with: buffer)
            var batchScanned = 0
            for (job, listing) in zip(batch, listings) {
                if listing.status == ECANCELED {
                    if isCancelled { break }
                    // One directory can fail with ECANCELED even while the scan is still wanted.
                    continue
                }
                // Never publish the partial totals of a failed read.
                guard !job.summarizing || listing.status == 0,
                      let contents = IndexFolderListing(items: listing.items, names: listing.names, path: job.path,
                                                        summarizing: job.summarizing) else { continue }
                var folders: [(offset: Int, path: String, noise: Bool)] = []
                for (offset, item) in contents.items.enumerated() where item.isDirectory && !item.isMountPoint {
                    let path = contents.path(of: item)
                    if !excluded.covers(path) { folders.append((offset, path, noiseFolders.contains(path))) }
                }
                batchScanned += listing.items.count
                batchResults.append(ScannedFolder(id: job.id, error: listing.status, listing: contents, folders: folders))
            }
            // Return jobs beyond the reader's byte budget along with newly discovered folders.
            var pending = Array(batch.dropFirst(listings.count))
            var overflowed = false
            store.write { store in
                for folder in batchResults {
                    let listing = folder.listing
                    let ids = listing.names.withUnsafeBytes {
                        store.appendChildren(listing.items, nameBuffer: $0, of: folder.id, folderKinds: listing.folderKinds)
                    }
                    guard ids.count == listing.items.count else { overflowed = true; continue }
                    if folder.error == 0 { store.finishScan(of: folder.id, directFiles: listing.directFiles) }
                    for child in folder.folders where child.offset < ids.count {
                        let childID = ids.lowerBound + Int32(child.offset)
                        if child.noise { store.markNoiseFolder(childID) }
                        pending.append(Job(id: childID, path: child.path, summarizing: store.summarizesFiles(in: childID)))
                    }
                }
            }
            batchResults.removeAll(keepingCapacity: true)
            if overflowed { cancel() }
            finish(adding: pending, scanned: batchScanned)
        }
    }

    /// Read a prefix in order. A temporary folder search reads on its own threads with the same budget.
    private func read(_ batch: [Job], with buffer: BulkDirectoryReader.ReadBuffer?) -> [IndexFolderReads.Listing] {
        if let reads { return reads.readScanBatch(batch.map(\.path)) { self.isCancelled } }
        guard let buffer else { return [] }
        var listings: [IndexFolderReads.Listing] = []
        var budget = IndexFolderReads.batchBytes
        for job in batch where !isCancelled {
            var listing = IndexFolderReads.Listing(status: 0)
            listing.status = BulkDirectoryReader.read(job.path, items: &listing.items, names: &listing.names,
                                                      buffer: buffer.raw) { self.isCancelled }
            listings.append(listing)
            budget -= listing.storageBytes
            if budget <= 0 || listing.status == ECANCELED { break }
        }
        return listings
    }

    private func nextJobs(threads: Int) -> [Job] {
        condition.lock()
        defer { condition.unlock() }
        while jobs.isEmpty && active > 0 && !cancelled { condition.wait() }
        guard !cancelled, !jobs.isEmpty else { return [] }
        let take = min(Self.batchLimit, max(1, (jobs.count + threads - 1) / max(1, threads)))
        let start = jobs.count - take
        let batch = Array(jobs[start...])
        jobs.removeLast(take)
        active += 1
        return batch
    }

    private func finish(adding children: [Job], scanned: Int) {
        condition.lock()
        if !cancelled { jobs.append(contentsOf: children) }
        active -= 1
        self.scanned += scanned
        if !children.isEmpty || active == 0 {
            condition.broadcast()
        }
        condition.unlock()
    }
}
