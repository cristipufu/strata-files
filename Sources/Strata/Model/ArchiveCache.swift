import CryptoKit
import Foundation
import StrataSupport
import Synchronization

/// Archives opened as folders. Each is extracted once (safely, see `Archiver`) into Strata's caches:
/// `Archives/<hash>/contents/…`, where the hash covers the archive's real path, identity, size and change times, so a
/// changed archive is extracted again. A `source` file next to the copy says which archive it came from (the copy's own
/// folder is always named `contents`, so no archive name can be mistaken for it).
///
/// The copy's files keep their usual permissions, so what you copy out is an ordinary file; Strata itself doesn't change
/// anything inside a copy. Copies not opened for a day, copies whose archive is gone and older copies of an archive
/// are removed, and the whole cache is kept under a size limit, least recently opened first.
package nonisolated enum ArchiveCache {
    package static let root: URL = {
        SecureStorage.Context.shared.caches.appending(path: "Archives", directoryHint: .isDirectory)
            .lexicallyStandardized
    }()

    private static let rootPath = root.path
    private static let copyName = "contents"
    private static let sourceByteLimit = 4096
    private static let maximumSourceDepth = 64
    /// Which archive each copy came from, by its top folder's path: asked for as views draw, so it's kept as this run
    /// made it, or as its bookkeeping file said the first time it was asked (once a launch, for copies left before).
    private static let sources = Mutex<[String: URL]>([:])
    /// Past this, the least recently opened copies go.
    package static let sizeLimit: Int64 = 10 << 30

    /// Where `archive`'s copy lives (whether or not it's been made). Nil when the archive can't be read.
    package static func folder(for archive: URL) -> URL? {
        let real = archive.resolvingSymlinksInPath()
        var info = stat()
        guard stat(real.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        // Tools that keep modification dates can't fake the change time or the file's identity.
        let key = "\(real.lexicallyStandardized.path)|\(info.st_dev)|\(info.st_ino)|\(info.st_size)|"
            + "\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec)|\(info.st_ctimespec.tv_sec).\(info.st_ctimespec.tv_nsec)"
        let hash = SHA256.hash(data: Data(key.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        return root.appending(path: hash, directoryHint: .isDirectory).appending(path: copyName, directoryHint: .isDirectory)
    }

    /// Where `archive`'s copy lives and whether it's finished (marked just used then), in one go: for asking away from
    /// the main thread, since the archive may be on a disk that doesn't answer. Nil when the archive can't be read.
    package static func lookup(_ archive: URL) -> (folder: URL, finished: Bool)? {
        if let folder = existing(for: archive) {
            touch(folder)
            return (folder, true)
        }
        return folder(for: archive).map { ($0, false) }
    }

    /// Whether the copy at `folder` is known finished in this run, without asking the disk: it's recorded when its job
    /// finishes it (on the job's worker, before its waiters hear), and when it's looked up or pruned.
    package static func isFinished(_ folder: URL) -> Bool {
        sources.withLock { $0[folder.path] != nil }
    }

    /// The finished copy of `archive`, if there is one.
    package static func existing(for archive: URL) -> URL? {
        guard let folder = folder(for: archive), learnSource(of: folder) == archive.resolvingSymlinksInPath().lexicallyStandardized,
              FileManager.default.fileExists(atPath: folder.path) else { return nil }
        return folder
    }

    /// Records where a finished copy came from, and removes older copies of the same archive.
    package static func finish(_ folder: URL, from archive: URL) throws {
        let source = archive.resolvingSymlinksInPath().lexicallyStandardized
        try Data(source.path.utf8).write(to: sourceFile(folder))
        sources.withLock { $0[folder.path] = source }
        for other in copies() where other.top.lexicallyStandardized != folder.lexicallyStandardized && other.source == source {
            setAside(other.entry)
        }
    }

    /// Whether `url` is the cache or inside it (an archive's copy).
    package static func contains(_ url: URL) -> Bool {
        contains(path: PathSpelling.short(url))
    }

    private static func contains(path: String) -> Bool {
        path == rootPath || path.hasPrefix(rootPath + "/")
    }

    /// For a folder inside an archive's copy: the archive, and the copy's top folder.
    package static func archive(containing url: URL) -> (archive: URL, top: URL)? {
        guard let top = copyRoot(containing: PathSpelling.short(url)),
              let archive = rememberedOrReadSource(of: top) else { return nil }
        return (archive, top)
    }

    private static func copyRoot(containing path: String) -> URL? {
        guard path.hasPrefix(rootPath + "/") else { return nil }
        let parts = path.dropFirst(rootPath.count + 1).split(separator: "/", maxSplits: 2)
        guard parts.count >= 2, parts[1] == copyName else { return nil }
        return root.appending(path: String(parts[0]), directoryHint: .isDirectory)
            .appending(path: copyName, directoryHint: .isDirectory)
    }

    private static func rememberedOrReadSource(of top: URL) -> URL? {
        knownSource(of: top) ?? learnSource(of: top)
    }

    private static func knownSource(of top: URL) -> URL? {
        sources.withLock { $0[top.path] }
    }

    /// The top of a copy stands for the archive file itself. A member is revealed inside
    /// its own copy even when its visible path runs through several nested archives.
    package struct Location {
        package let visible: URL
        package let itemToReveal: URL
    }

    /// A restored folder can be read before startup pruning has learned its sources.
    static func rememberLocation(of folder: URL) {
        _ = resolve(folder, source: rememberedOrReadSource)
    }

    package static func location(of url: URL) -> Location? {
        resolve(url, source: knownSource)
    }

    private static func resolve(_ url: URL, source: (URL) -> URL?) -> Location? {
        var path = PathSpelling.short(url)
        var visible = url, item = url
        var visited = Set<String>()
        while contains(path: path) {
            guard visited.count < maximumSourceDepth, let top = copyRoot(containing: path),
                  visited.insert(top.path).inserted, let archive = source(top) else { return nil }
            let member = path.dropFirst(top.path.count + 1)
            if member.isEmpty && visited.count == 1 { item = archive }
            visible = member.isEmpty ? archive : archive.appending(path: String(member),
                directoryHint: visible.hasDirectoryPath ? .isDirectory : .notDirectory)
            path = PathSpelling.short(visible)
        }
        return Location(visible: visible, itemToReveal: item)
    }

    /// Marks a copy as just used, so pruning keeps it.
    package static func touch(_ folder: URL) {
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: folder.deletingLastPathComponent().path)
    }

    /// Removes copies not opened for `age`, copies whose archive is gone (or unfinished ones), and then the least
    /// recently opened until the cache is under `sizeLimit`. `keeping`: top folders in use (shown, being made) stay.
    package static func prune(olderThan age: TimeInterval = 24 * 60 * 60, keeping keep: Set<String> = []) {
        var survivors: [(entry: URL, used: Date, size: Int64)] = []
        for copy in copies() {
            if keep.contains(copy.top.lexicallyStandardized.path) { continue }
            // Read fresh: an open in another window may have just marked it used.
            let used = (try? URL(fileURLWithPath: copy.entry.path).resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? .distantPast
            let idle = Date().timeIntervalSince(used)
            // Unfinished copies (no source yet) are only left alone while they could still be being made.
            let sourceGone = copy.source.map { !FileManager.default.fileExists(atPath: $0.path) } ?? (idle > 60 * 60)
            if idle > age || sourceGone {
                remove(copy.entry)
            } else {
                survivors.append((copy.entry, used, size(of: copy.entry)))
            }
        }
        var total = survivors.map(\.size).saturatingSum
        for copy in survivors.sorted(by: { $0.used < $1.used }) where total > sizeLimit {
            remove(copy.entry)
            total = max(0, total - copy.size)
        }
    }

    /// Removes a copy's `<hash>` folder (made writable and cleared first, whatever the archive set). Never the cache
    /// itself or anything outside it.
    package static func remove(_ entry: URL) {
        let path = entry.lexicallyStandardized.path
        guard path.hasPrefix(rootPath + "/"), !path.dropFirst(rootPath.count + 1).contains("/") else { return }
        forget(entry)
        Archiver.removeTree(entry)
    }

    /// `remove` for the main thread: the copy's `<hash>` folder leaves its place at once (one rename, however big the
    /// copy) and is removed away from the main thread. One left by a quit goes at the next prune, as an unfinished
    /// copy. Returns where it was set aside; nil when it wasn't a whole copy of the cache, or wasn't there.
    @discardableResult
    package static func setAside(_ entry: URL) -> URL? {
        let path = entry.lexicallyStandardized.path
        guard path.hasPrefix(rootPath + "/"), !path.dropFirst(rootPath.count + 1).contains("/") else { return nil }
        let aside = root.appending(path: "removing-" + UUID().uuidString, directoryHint: .isDirectory)
        guard renamex_np(path, aside.path, UInt32(RENAME_EXCL)) == 0 else { return nil }
        forget(entry)
        DispatchQueue.global(qos: .utility).async { remove(aside) }
        return aside
    }

    // MARK: - Private

    private static func sourceFile(_ folder: URL) -> URL {
        folder.deletingLastPathComponent().appending(path: "source")
    }

    /// What `folder`'s bookkeeping file says it came from, kept for the next time it's asked.
    private static func learnSource(of folder: URL) -> URL? {
        let source = source(of: folder)
        if let source { sources.withLock { $0[folder.path] = source } }
        return source
    }

    private static func forget(_ entry: URL) {
        let top = entry.appending(path: copyName, directoryHint: .isDirectory).path
        sources.withLock { $0[top] = nil }
    }

    private static func source(of folder: URL) -> URL? {
        do {
            let metadata = try FileReadSource(sourceFile(folder), resolveParent: false)
            guard metadata.size >= 0, metadata.size < sourceByteLimit else { return nil }
            let file = try metadata.open()
            defer { try? file.close() }
            guard let data = try file.read(upToCount: sourceByteLimit), data.count < sourceByteLimit,
                  let path = String(data: data, encoding: .utf8), path.hasPrefix("/") else { return nil }
            try metadata.verify(file)
            let url = URL(fileURLWithPath: path).lexicallyStandardized
            // An archive is never inside the cache's own bookkeeping folder.
            return url.path == rootPath ? nil : url
        } catch { return nil }
    }

    /// Every copy: its `<hash>` folder, its top folder, and the archive it came from (nil when unfinished).
    private static func copies() -> [(entry: URL, top: URL, source: URL?)] {
        let entries = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        return entries.map { entry in
            let top = entry.appending(path: copyName, directoryHint: .isDirectory)
            return (entry, top, learnSource(of: top))
        }
    }

    private static func size(of folder: URL) -> Int64 {
        var total: Int64 = 0
        let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.totalFileAllocatedSizeKey], options: [])
        while let url = walker?.nextObject() as? URL {
            total = [total, Int64((try? url.resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?.totalFileAllocatedSize ?? 0)].saturatingSum
        }
        return total
    }
}
