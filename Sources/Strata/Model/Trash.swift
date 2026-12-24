import AppKit
import StrataSupport
import Synchronization

extension Notification.Name {
    /// Posted after Strata empties the Trash or deletes something for good.
    package static let trashChanged = Notification.Name("StrataTrashChanged")
}

/// Your Trash: each disk's Trash folder, where an item in it came from (for Put Back), and emptying it.
package enum Trash {
    /// The startup disk's Trash, in your home folder.
    package nonisolated static let home = FileManager.default.homeDirectoryForCurrentUser
        .appending(path: ".Trash", directoryHint: .isDirectory).lexicallyStandardized
    nonisolated private static let homePath = PathSpelling.short(home)
    nonisolated private static let homePathLower = homePath.lowercased()
    nonisolated private static let uid = String(getuid())
    /// Whether the home folder's disk ignores case in names, so any spelling of the home Trash is it: read once, the
    /// first time a Trash is asked about, never per question.
    nonisolated private static let homeIgnoresCase: Bool = {
        let values = try? home.deletingLastPathComponent().resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
        return values?.volumeSupportsCaseSensitiveNames != true
    }()

    /// Whether `path` (spelled short) is the home Trash, or in it when `within`.
    nonisolated private static func namesHomeTrash(_ path: String, within: Bool = false) -> Bool {
        let spelled = homeIgnoresCase ? path.lowercased() : path
        let trash = homeIgnoresCase ? homePathLower : homePath
        return within ? spelled.hasPrefix(trash + "/") : spelled == trash
    }

    /// One disk's Trash and what's in it.
    package struct Contents: Sendable {
        package let folder: URL
        /// The disk's name ("Macintosh HD", "Backup").
        package let disk: String
        package let count: Int
    }

    /// Ask about the disk containing the name being removed. A selected link can point to another disk.
    nonisolated static func hasObstructedRoot(for item: URL) -> Bool {
        let parent = URL(filePath: item.deletingLastPathComponent().path, directoryHint: .isDirectory)
        guard let volume = try? parent.resourceValues(forKeys: [.volumeURLKey, .volumeIsLocalKey]),
              volume.volumeIsLocal == true, let root = volume.volume, root.path != "/" else { return false }
        let marker = root.appending(path: ".Trashes", directoryHint: .notDirectory)
        var info = stat()
        return lstat(marker.path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
    }

    /// Every Trash of yours: the home one and each other local disk's `.Trashes/<your user id>`. Only real folders
    /// count: a disk could carry a symlink there, and emptying must never reach anything outside the Trash. Network
    /// disks are left out (their server could swap a folder for a link between a check and a delete).
    package nonisolated static func folders() -> [URL] {
        var result: [URL] = []
        if isRealFolder(home) { result.append(home) }
        let keys: [URLResourceKey] = [.volumeIsLocalKey]
        let volumes = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? []
        for volume in volumes where volume.path != "/" {
            guard (try? volume.resourceValues(forKeys: Set(keys)))?.volumeIsLocal == true else { continue }
            let trashes = volume.appending(path: ".Trashes", directoryHint: .isDirectory)
            let mine = trashes.appending(path: uid, directoryHint: .isDirectory)
            if isRealFolder(trashes), isRealFolder(mine) { result.append(mine) }
        }
        return result
    }

    /// Whether `folder` is one of your Trash folders, judged by where it is, without asking the disk: fit for the main
    /// thread. The home Trash is any spelling of its path where the home disk ignores case; another disk's is
    /// `.Trashes/<your user id>` at the top of a disk the kernel lists.
    package nonisolated static func isTrash(_ folder: URL) -> Bool {
        isTrash(path: PathSpelling.short(folder))
    }

    private nonisolated static func isTrash(path: String) -> Bool {
        if namesHomeTrash(path) { return true }
        guard path.hasSuffix("/" + uid) else { return false }
        let trashes = (path as NSString).deletingLastPathComponent
        guard (trashes as NSString).lastPathComponent.lowercased() == ".trashes" else { return false }
        // A disk's own Trash: the folder above is where the kernel says a disk is mounted (in its spelling), asked at
        // once, never of the disk (on a share that stopped answering, the disk can't say). Mount points are named on
        // the startup disk, compared as it compares names.
        let top = PathSpelling.system((trashes as NSString).deletingLastPathComponent)
        let mounts = MountPoints.current()
        return mounts.contains(top) || homeIgnoresCase && mounts.contains { $0.lowercased() == top.lowercased() }
    }

    /// Whether `url` is a Trash however its path is spelled: through a link to a folder on the way, say. A link to a
    /// Trash is only a link.
    package nonisolated static func isTrash(anySpelling url: URL) -> Bool {
        isTrash(url) || isTrash(url.deletingLastPathComponent().resolvingSymlinksInPath().appending(path: url.lastPathComponent))
    }

    /// Whether `item` sits directly in a Trash (things inside a trashed folder can't be put back on their own).
    package nonisolated static func contains(_ item: URL) -> Bool {
        isTrash(item.deletingLastPathComponent())
    }

    /// Whether `url` is in a Trash at any depth (any spelling of its path's case).
    package nonisolated static func isInTrash(_ url: URL) -> Bool {
        isInTrash(path: PathSpelling.short(url))
    }

    package nonisolated static func protects(_ entry: FileEntry) -> Bool {
        isTrash(path: entry.locationKey) || isInTrash(path: entry.locationKey)
    }

    private nonisolated static func isInTrash(path: String) -> Bool {
        if namesHomeTrash(path, within: true) { return true }
        // Other disks' Trashes: `/Volumes/<disk>/.Trashes/<uid>/…`.
        guard path.lowercased().contains("/.trashes/") else { return false }
        var folder = (path as NSString).deletingLastPathComponent
        while folder != "/" {
            if isTrash(URL(filePath: folder, directoryHint: .isDirectory)) { return true }
            folder = (folder as NSString).deletingLastPathComponent
        }
        return false
    }

    /// The home Trash's symbol, full or empty like the Dock's (empty when Strata can't look: that needs Full Disk
    /// Access), read away from the main thread.
    @concurrent package static func homeSymbol() async -> String { isHomeEmpty ? "trash" : "trash.fill" }

    /// Whether the home Trash has anything in it (for its icon). Reads at most a few entries.
    package nonisolated static var isHomeEmpty: Bool {
        guard let dir = opendir(homePath) else { return true }
        defer { closedir(dir) }
        while let entry = readdir(dir) {
            guard let name = DirectoryEntryName.read(entry) else { return false }
            if name != ".", name != "..", name != ".DS_Store" { return false }
        }
        return true
    }

    /// What every Trash holds, per disk.
    @concurrent
    package static func contents() async -> [Contents] {
        folders().map { folder in
            let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
            let volume = folder.path == homePath ? URL(fileURLWithPath: "/") : folder.deletingLastPathComponent().deletingLastPathComponent()
            let disk = (try? volume.resourceValues(forKeys: [.volumeLocalizedNameKey]))?.volumeLocalizedName ?? volume.lastPathComponent
            return Contents(folder: folder, disk: disk, count: names.filter { $0 != ".DS_Store" }.count)
        }
    }

    // MARK: - Put Back

    /// A Trash's Put Back records and when they were written.
    package typealias RecordReader = @Sendable (_ trash: URL) -> (records: [String: DSStore.PutBack], written: Date)

    /// Where each of `items` (directly in a Trash) was before it went there. `history` (the window's History) knows
    /// what Strata trashed; the Trash's records, as `records` reads them, know what Finder and other apps trashed
    /// (Finder writes its records a little later). Items whose origin isn't known, or would be unsafe to restore to,
    /// are left out.
    @concurrent
    package static func originalLocations(of items: [URL], history: [OperationLog.Entry],
                                          records: RecordReader) async -> [URL: URL] {
        let items = items.filter(contains)
        guard !items.isEmpty else { return [:] }
        let moved = OperationLog.movedFrom(items, in: history)
        var result: [URL: URL] = [:]
        var needRecords: [URL] = []
        for item in items {
            // History wins unless the item was put in the Trash again after Strata last put it there (by Finder, say).
            if let hit = moved[item.lexicallyStandardized.path], !isInTrash(hit.from),
               hit.date.timeIntervalSince(arrived(item) ?? .distantPast) > -5 {
                result[item] = hit.from
            } else {
                needRecords.append(item)
            }
        }
        for (trash, inTrash) in Dictionary(grouping: needRecords, by: { $0.deletingLastPathComponent().lexicallyStandardized }) {
            let (kept, written) = records(trash)
            for item in inTrash {
                // A record older than the item is about something else that once had its name. (Disks that keep no
                // such dates, like most USB sticks, can't tell: the record is taken.)
                guard let record = kept[item.lastPathComponent],
                      arrived(item).map({ written.timeIntervalSince($0) > -2 }) ?? true,
                      let location = location(record, of: item, onDiskOf: trash) else { continue }
                result[item] = location
            }
        }
        return result
    }

    /// Where a record says `item` came from: its folder is relative to the root of the disk the Trash is on. Records are
    /// untrusted, so the result must stay on that disk without passing through a symlink, use plain names (never ".."),
    /// keep the item's extension, and not be in a Trash.
    package nonisolated static func location(_ record: DSStore.PutBack, of item: URL, onDiskOf trash: URL) -> URL? {
        let parts = record.folder.split(separator: "/").map(String.init)
        let names = parts + [record.name]
        guard !record.name.isEmpty, !record.name.contains("/"),
              !names.contains(where: { $0 == "." || $0 == ".." || $0.contains("\0") }),
              (record.name as NSString).pathExtension.lowercased() == item.pathExtension.lowercased() else { return nil }
        // The home Trash is on the startup disk ("/"); any other is `<disk>/.Trashes/<uid>`.
        let base = trash.lexicallyStandardized.path == homePath ? URL(fileURLWithPath: "/", isDirectory: true)
                                                              : trash.deletingLastPathComponent().deletingLastPathComponent()
        var info = stat()
        guard lstat(trash.path, &info) == 0 else { return nil }
        let device = info.st_dev
        var url = base
        var exists = true
        for part in parts {
            url.append(path: part, directoryHint: .isDirectory)
            // Existing folders on the way must be real folders on the Trash's disk; missing ones are made.
            guard exists else { continue }
            if lstat(url.path, &info) != 0 { exists = false; continue }
            guard info.st_mode & S_IFMT == S_IFDIR, info.st_dev == device else { return nil }
        }
        url.append(path: record.name)
        // Judged on the real path, so another spelling of a Trash's name ("Users/me/.TRASH/") can't slip through.
        return isInTrash(url) || isInTrash(canonical(url)) ? nil : url
    }

    /// `url` with its deepest existing folder resolved by the system (real case, no links), the rest appended.
    nonisolated private static func canonical(_ url: URL) -> URL {
        var existing = url.deletingLastPathComponent()
        var rest = [url.lastPathComponent]
        while existing.path != "/", access(existing.path, F_OK) != 0 {
            rest.insert(existing.lastPathComponent, at: 0)
            existing.deleteLastPathComponent()
        }
        guard let real = realpath(existing.path, nil) else { return url }
        defer { free(real) }
        var result = URL(fileURLWithPath: String(cString: real), isDirectory: true)
        for part in rest { result.append(path: part) }
        return result
    }

    // MARK: - Emptying

    /// What emptying did: how many items went, and the items, or Trash folders, that couldn't (a locked file, say),
    /// with why.
    package struct Emptied {
        package var removed = 0
        package var failures: [(url: URL, error: Error)] = []
    }

    /// Deletes everything in every Trash for good, off the main thread. Each Trash's records file goes too: its Put
    /// Back records would be stale.
    @concurrent
    package static func empty() async -> Emptied {
        empty(folders())
    }

    /// Deletes everything in `trashes`, which must be Trash folders (see `folders()`). Each Trash is opened once, never
    /// through a link, and everything is deleted relative to that open folder: swapping a folder for a link while it
    /// runs can't redirect the deletion anywhere else. `listing` lists an open folder whole or fails.
    package nonisolated static func empty(_ trashes: [URL],
                                  listing: (Int32) throws -> [String] = ChosenFile.names(in:)) -> Emptied {
        var emptied = Emptied()
        for folder in trashes {
            let fd = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            // One that's gone meanwhile has nothing to empty.
            guard fd >= 0 else {
                let error = errno
                if error != ENOENT { emptied.failures.append(failure(folder, error)) }
                continue
            }
            defer { close(fd) }
            var listError: Int32 = 0
            for name in entries(fd, listing, error: &listError) {
                let error = removeTree(in: fd, name, listing: listing)
                // The Trash's records file isn't one of its items, and one that went meanwhile (emptied elsewhere, say)
                // wasn't deleted here and didn't fail.
                guard name != ".DS_Store", error != ENOENT else { continue }
                if error == 0 {
                    emptied.removed += 1
                } else {
                    emptied.failures.append(failure(folder.appending(path: name), error))
                }
            }
            if listError != 0 { emptied.failures.append(failure(folder, listError)) }
        }
        return emptied
    }

    nonisolated private static func failure(_ url: URL, _ code: Int32) -> (url: URL, error: Error) {
        (url, POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO))
    }

    /// The names in an open folder: none from one that can't be listed whole, so that nothing in it is deleted as if
    /// the rest weren't there, and `error` says why. Never ENOENT, which says that an item itself is gone.
    nonisolated private static func entries(_ fd: Int32, _ listing: (Int32) throws -> [String],
                                            error: inout Int32) -> [String] {
        do {
            return try listing(fd)
        } catch let thrown {
            let code = (thrown as? POSIXError)?.code.rawValue ?? EIO
            error = code == ENOENT ? EIO : code
            return []
        }
    }

    /// Deletes `name` in the open folder `parent`: a file or link directly, a folder after its contents (opened without
    /// following links). Returns 0, or the first error (a locked file, say).
    nonisolated private static func removeTree(in parent: Int32, _ name: String, depth: Int = 0,
                                               listing: (Int32) throws -> [String]) -> Int32 {
        if unlinkat(parent, name, 0) == 0 { return 0 }
        let unlinkError = errno
        guard depth < 128 else { return ELOOP }
        var info = stat()
        if fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
           (info.st_mode & S_IFMT) == S_IFDIR,
           info.st_flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE) == 0,
           (info.st_mode & S_IRWXU) != S_IRWXU {
            _ = fchmodat(parent, name, (info.st_mode & 0o7777) | S_IRWXU, AT_SYMLINK_NOFOLLOW)
        }
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        // Not a folder: why the file itself couldn't be deleted (locked, say).
        guard fd >= 0 else { return errno == ENOTDIR || errno == ELOOP ? unlinkError : errno }
        var firstError: Int32 = 0
        for child in entries(fd, listing, error: &firstError) {
            let error = removeTree(in: fd, child, depth: depth + 1, listing: listing)
            // One that went meanwhile never stands for a folder that's gone too, hiding why a sibling stayed.
            if firstError == 0, error != ENOENT { firstError = error }
        }
        close(fd)
        // Gone after all: it held nothing, whatever its listing said.
        guard unlinkat(parent, name, AT_REMOVEDIR) != 0 else { return 0 }
        return firstError != 0 ? firstError : errno
    }

    // MARK: - Private

    nonisolated static func unavailable(_ error: Error) -> Bool {
        if let cocoa = error as? CocoaError {
            return [.fileWriteNoPermission, .fileReadNoPermission, .featureUnsupported].contains(cocoa.code)
        }
        guard let posix = error as? POSIXError else { return false }
        return [.EPERM, .EACCES, .ENOTSUP, .EOPNOTSUPP].contains(posix.code)
    }

    private nonisolated static let retryDelay = Duration.milliseconds(250)
    private nonisolated static let lastNumberedName = 100

    /// A mount can deny listing its Trash and fail access(W_OK) while allowing a rename.
    /// Open for traversal only. A missing or inaccessible Trash may warrant asking about deletion.
    @concurrent static func move(_ item: ChosenFile, on root: URL, deniedRoots: inout Set<FilePathKey>,
                                 using attempt: @escaping ExclusiveRename.Attempt = ExclusiveRename.native,
                                 pause: @Sendable () async throws -> Void = { try await Task.sleep(for: retryDelay) }) async throws -> URL? {
        try Task.checkCancellation()
        let folder = root.appending(path: ".Trashes/\(uid)", directoryHint: .isDirectory)
        guard let directory = try await openVolumeTrash(folder, root: root, deniedRoots: &deniedRoots, pause: pause) else { return nil }
        return try place(item, in: directory, at: folder, using: attempt)
    }

    private nonisolated static func openTrash(_ folder: URL) -> Int32 {
        open(folder.path, O_SEARCH | O_NOFOLLOW_ANY | O_CLOEXEC)
    }

    /// A native failure can briefly block traversal on gocryptfs. Wait at most once per persistently denied mount.
    private nonisolated static func openVolumeTrash(_ folder: URL, root: URL, deniedRoots: inout Set<FilePathKey>,
                                                    pause: @Sendable () async throws -> Void) async throws -> OpenDirectory? {
        let key = FilePathKey(root)
        let retry = !deniedRoots.contains(key)
        var destination = openTrash(folder)
        if destination < 0, errno == EACCES, retry {
            try await pause()
            try Task.checkCancellation()
            destination = openTrash(folder)
        }
        guard destination >= 0 else {
            let code = errno
            if code == EACCES { deniedRoots.insert(key) }
            if [ENOENT, EACCES, EPERM, ENOTSUP].contains(code) { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        deniedRoots.remove(key)
        return try OpenDirectory(taking: destination)
    }

    private nonisolated static func verifyTrash(_ descriptor: Int32, for item: ChosenFile) throws {
        var trash = stat()
        guard fstat(descriptor, &trash) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard trash.st_mode & S_IFMT == S_IFDIR, trash.st_uid == getuid(), trash.st_dev == item.identity.device,
              trash.st_mode & (S_IWGRP | S_IWOTH) == 0 else { throw FileIdentity.Mismatch() }
    }

    private nonisolated static func place(_ item: ChosenFile, in directory: OpenDirectory, at folder: URL,
                                          using attempt: @escaping ExclusiveRename.Attempt) throws -> URL? {
        // The Trash's Finder records are never an available item name.
        let start = item.url.lastPathComponent.lowercased() == ".ds_store" ? 2 : 1
        for number in start...(lastNumberedName + 1) {
            try Task.checkCancellation()
            // A collision on a share can take long enough for either parent to have changed.
            let current = openTrash(folder)
            guard current >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            defer { close(current) }
            try directory.verify(reopened: current)
            try verifyTrash(current, for: item)
            do {
                return try item.withParent { parent, name, info in
                    let keepExtension = info.st_mode & S_IFMT != S_IFDIR
                    let suffix = number > lastNumberedName ? UUID().uuidString : String(number)
                    let target = number == 1 ? name : FileOps.name(name, adding: " " + suffix, keepingExtension: keepExtension)
                    try ExclusiveRename.move(name, in: parent, to: target, in: current, expected: item.identity, using: attempt)
                    return folder.appending(path: target, directoryHint: .notDirectory)
                }
            } catch let error as POSIXError where error.code == .EEXIST || error.code == .ENOTEMPTY {
                continue
            } catch where unavailable(error) {
                // Source permissions can also deny a rename. They do not prove this Trash is unavailable.
                guard faccessat(current, ".", W_OK | X_OK, 0) != 0, errno == EACCES || errno == EPERM else { throw error }
                return nil
            }
        }
        throw POSIXError(.EEXIST)
    }

    package nonisolated static func canDelete(_ item: ChosenFile) -> Bool {
        guard FileManager.default.isDeletableFile(atPath: item.url.path) else { return false }
        return (try? item.withParent { parent, _, info in
            info.st_flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE | UF_APPEND | SF_APPEND) == 0
                && faccessat(parent, ".", W_OK | X_OK, 0) == 0
        }) == true
    }

    nonisolated private static func isRealFolder(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
    }

    /// When `item` arrived where it is: the date it was added to its folder, or, on disks that don't keep that (FAT,
    /// exFAT), when its attributes last changed (a move updates it).
    nonisolated private static func arrived(_ item: URL) -> Date? {
        let values = try? item.resourceValues(forKeys: [.addedToDirectoryDateKey, .attributeModificationDateKey])
        return values?.addedToDirectoryDate ?? values?.attributeModificationDate
    }

    /// Put Back records for one Trash and when they were written, read again only when the records file changes.
    nonisolated private static let recordCache = Mutex<[String: (modified: Date, records: [String: DSStore.PutBack])]>([:])

    nonisolated package static func finderRecords(_ trash: URL) -> (records: [String: DSStore.PutBack], written: Date) {
        let file = trash.appending(path: ".DS_Store")
        guard let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        else { return ([:], .distantPast) }
        if let cached = recordCache.withLock({ $0[trash.path] }), cached.modified == modified { return (cached.records, modified) }
        let records = DSStore.putBackRecords(at: file)
        recordCache.withLock { $0[trash.path] = (modified, records) }
        return (records, modified)
    }
}
