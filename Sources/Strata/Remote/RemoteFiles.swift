import Darwin
import Foundation
import Synchronization

/// Reads servers' folders into their copies (see `RemoteCopies`) and makes changes on servers.
///
/// A folder is listed when it's shown and applied like a container's (`CopyWriter.apply`: folders, links kept inside
/// the copy, files as placeholders). Small files are fetched right after; anything else when it's opened, previewed or
/// copied. Changes (a new folder, a rename, a deletion, files dropped in) happen on the server first, then the folder
/// is listed again, so the copy only ever shows what the server has.
package actor RemoteFiles {
    package static let shared = RemoteFiles(sessions: .shared, copies: .shared)

    /// A folder listed this recently isn't listed again (several views load the same folder).
    package static let freshFor: TimeInterval = 10
    /// Fetched with their folder's listing: files up to this size…
    package static let eagerFileSize: Int64 = 256 << 10
    /// …up to this much per folder…
    package static let eagerFolderBytes: Int64 = 8 << 20
    /// …and this many.
    package static let eagerFolderCount = 100

    package nonisolated let copies: RemoteCopyStore
    /// Where players stream this app's server files from (see `MediaStreamServer`).
    package nonisolated let streams = MediaStreamServer()
    private let now: @Sendable () -> Date
    private let treeDepthLimit: Int
    private let readDirectory: @Sendable (URL) throws -> [String]
    private let removeCopy: @Sendable (String) -> Void
    private var removals: [String: Task<Void, Never>] = [:]
    /// Where connections come from (tests give a local one).
    private let backends: @Sendable (String) async throws -> any RemoteBackend
    private let serverBackends: @Sendable (RemoteServer) async throws -> any RemoteBackend
    private let retire: @Sendable (String, any RemoteBackend) async -> Void
    private var previews = CopyFetches()
    private var listings = CopyListings()
    /// A failed read after a write leaves old rows in the local copy. Don't act on them until a fresh read lands.
    private nonisolated let unverifiedFolders = Mutex<Set<FilePathKey>>([])
    package private(set) var fetches = CopyFetches()
    private var eager: [String: [UUID: Task<Void, Never>]] = [:]
    /// Listed permissions of files still to fetch, by local path.
    private var modes: [String: UInt32] = [:]
    /// Servers whose copies are being removed: nothing new starts in them.
    package private(set) var closing: Set<String> = []

    package init(sessions: RemoteSessions, copies: RemoteCopyStore, now: @escaping @Sendable () -> Date = { Date() },
         removeCopy: (@Sendable (String) -> Void)? = nil) {
        self.init(copies: copies, now: now, backends: { try await sessions.backend(for: $0) },
                  serverBackends: { try await sessions.backend(for: $0) },
                  retire: { await sessions.retire($1, for: $0) }, removeCopy: removeCopy)
    }

    /// Standalone backends can omit pool retirement. A managed source must supply its matching retirement callback.
    package init(copies: RemoteCopyStore, now: @escaping @Sendable () -> Date = { Date() },
         backends: @escaping @Sendable (String) async throws -> any RemoteBackend,
         serverBackends: (@Sendable (RemoteServer) async throws -> any RemoteBackend)? = nil,
         retire: @escaping @Sendable (String, any RemoteBackend) async -> Void = { _, _ in },
         removeCopy: (@Sendable (String) -> Void)? = nil, treeDepthLimit: Int = 512,
         readDirectory: @escaping @Sendable (URL) throws -> [String] = {
             try FileManager.default.contentsOfDirectory(atPath: $0.path)
         }) {
        self.treeDepthLimit = min(512, max(1, treeDepthLimit))
        self.readDirectory = readDirectory
        self.copies = copies
        self.backends = backends
        self.serverBackends = serverBackends ?? { server in
            let top = copies.top(of: server.id)
            if let current = copies.server(containing: top)?.server, current != server { throw CancellationError() }
            return try await backends(server.id)
        }
        self.retire = retire
        self.now = now
        self.removeCopy = removeCopy ?? { copies.remove($0) }
    }

    /// The server's connection, for reads beside the copy (streaming).
    func backend(for server: RemoteServer) async throws -> any RemoteBackend { try await serverBackends(server) }

    // MARK: - Listing

    /// Brings the copy's `folder` up to date with the server. Problems are reported with `.containerCopyProblem` (the
    /// window shows them over the folder); what's in the copy stays as it was.
    package func refresh(_ folder: URL) async {
        try? await update(folder)
    }

    private func update(_ folder: URL, startingPath: String? = nil) async throws {
        try Task.checkCancellation()
        guard let (server, top) = copies.server(containing: folder), !closing.contains(server.id) else { throw CancellationError() }
        let real = folder.resolvingSymlinksInPath().lexicallyStandardized
        guard let path = RemoteCopies.remotePath(of: real, top: top) else { throw CocoaError(.fileReadNoPermission) }
        let key = real.path
        while !closing.contains(server.id),
              let request = listings.request(for: key, now: now(), canReuse: { Self.isCachedFolder(real) }, start: {
                  Task { try await self.list(real, path: path, startingPath: startingPath, server: server, top: top) }
              }) {
            let result = await request.task.result
            let repeatRead = listings.finish(request, for: key, freshFor: try? result.get(), now: now())
            try Task.checkCancellation()
            try ensureCurrent(server, top: top)
            if !repeatRead {
                _ = try result.get()
                _ = unverifiedFolders.withLock { $0.remove(FilePathKey(folder)) }
                return
            }
        }
        try ensureCurrent(server, top: top)
    }

    /// A parent listing may have removed the folder from the copy while its own listing was still fresh.
    private static func isCachedFolder(_ folder: URL) -> Bool {
        var info = stat()
        return stat(folder.path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
    }

    /// The next `refresh` of `folder` (and of folders in it) lists it again, even one under way.
    package func invalidate(_ folder: URL) {
        let key = folder.resolvingSymlinksInPath().lexicallyStandardized.path
        listings.invalidate(under: key)
    }

    package func accountPage(_ server: RemoteServer, prefix: String, after token: String?) async throws -> ObjectBucketPage {
        let top = copies.top(of: server.id)
        try ensureCurrent(server, top: top)
        guard server.browsesBuckets, let account = try await serverBackends(server) as? ObjectAccountBackend else { throw RemoteError.unknownServer }
        let page = try await account.page(prefix: prefix, after: token)
        try ensureCurrent(server, top: top)
        return page
    }

    package func openBucket(_ bucket: ObjectBucket, on server: RemoteServer) async throws -> URL {
        let top = copies.top(of: server.id)
        try ensureCurrent(server, top: top)
        guard server.browsesBuckets, let account = try await serverBackends(server) as? ObjectAccountBackend else { throw RemoteError.unknownServer }
        try await account.visit(bucket)
        try ensureCurrent(server, top: top)
        return try copies.prepareBucket(bucket.name, on: server)
    }

    package func openBucket(_ name: String, on server: RemoteServer) async throws -> URL {
        let top = copies.top(of: server.id)
        try ensureCurrent(server, top: top)
        guard server.browsesBuckets, server.kind.acceptsBucket(name) else { throw RemoteError.unknownServer }
        let backend = try await serverBackends(server)
        guard try await backend.kind(of: "/" + name) == .folder else { throw CocoaError(.fileReadNoSuchFile) }
        try ensureCurrent(server, top: top)
        return try copies.prepareBucket(name, on: server)
    }

    /// SFTP can open a known path even when none of its parents can be listed. Let the server answer for that
    /// folder and share its listing with the browser. Only a missing folder warrants falling back to the root.
    package func reveal(_ url: URL, startingPath: String? = nil) async throws -> Bool {
        guard let (server, top) = copies.server(containing: url), let path = copies.serverPath(of: url, top: top) else { return false }
        if server.kind == .sftp {
            let start = startingPath.map { "/" + PathSpelling.normalizedComponents($0).joined(separator: "/") } ?? path
            do { try await update(url, startingPath: start) }
            catch SFTPError.status(SFTPError.noSuchFile, _) where path != "/" { return false }
            try ensureCurrent(server, top: top)
            return true
        }
        var current = top
        var parts = PathSpelling.normalizedComponents(path)[...]
        if server.browsesBuckets, let bucket = parts.popFirst() {
            guard let opened = try? await openBucket(bucket, on: server) else { return false }
            current = opened
        }
        for part in parts {
            await refresh(current)
            current = current.appending(path: part)
            guard Self.isCachedFolder(current) else { return false }
        }
        return true
    }

    /// A URL without a parent listing may have lost accents. Only try another spelling on a missing
    /// starting folder. A known component always keeps its listed spelling, including on the retry.
    private func readFolder(_ path: String, startingPath: String?, on server: RemoteServer, top: URL,
                            backend: any RemoteBackend) async throws -> (String, [ListedEntry]) {
        let requested = startingPath.flatMap { $0 == path ? $0 : nil } ?? path
        let exact = copies.nameSnapshot.resolve(requested, under: top)
        do { return (exact, try await backend.list(exact)) }
        catch {
            guard startingPath != nil, case SFTPError.status(SFTPError.noSuchFile, _) = error else { throw error }
            try ensureCurrent(server, top: top)
            let composed = copies.nameSnapshot.resolve(requested, under: top, composeUnknown: true)
            guard !composed.utf8.elementsEqual(exact.utf8) else { throw error }
            return (composed, try await backend.list(composed))
        }
    }

    private func list(_ folder: URL, path localPath: String, startingPath: String?, server: RemoteServer, top: URL) async throws -> TimeInterval? {
        var acquired: (any RemoteBackend)?
        do {
            try ensureCurrent(server, top: top)
            if server.browsesBuckets, localPath == "/" { return Self.freshFor }
            let backend = try await serverBackends(server)
            acquired = backend
            try ensureCurrent(server, top: top)
            let (path, entries) = try await readFolder(localPath, startingPath: startingPath, on: server, top: top, backend: backend)
            try ensureCurrent(server, top: top)
            try verifySpelling(path, under: top)
            let identity = try copies.prepareListing(path, on: server)
            let visible = try applyListing(entries, in: folder, path: path, top: top, expected: identity)
            previews.supersede(folder.path)
            prefetch(visible, in: folder, path: path, on: server)
            return Self.freshFor
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // A late timeout belongs to the connection that made this read, never its replacement or another pool.
            if case SFTPError.stoppedAnswering = error, let acquired { await retire(server.id, acquired) }
            try ensureCurrent(server, top: top)
            await Self.report(error, folder: folder, copyRoot: copies.root.path)
            throw error
        }
    }

    /// The server actor installs the placeholders, names and permissions as one operation for both readers.
    @discardableResult
    private func applyListing(_ entries: [ListedEntry], in folder: URL, path: String, top: URL, expected: FileIdentity) throws -> [ListedEntry] {
        let listing = try CopyWriter.apply(entries, contents: [:], to: folder, containerPath: path, top: top, expected: expected)
        copies.spellings.record(listing, at: path, under: top)
        for name in listing.removedFolders { listings.invalidate(under: folder.appending(path: name).path) }
        if modes.count > 200_000 { modes.removeAll() }
        for entry in listing.visible where entry.kind == .file {
            modes[folder.appending(path: entry.name).path] = entry.mode
        }
        return listing.visible
    }

    /// Private files wait until opened. Bucket objects have no Unix permissions.
    private func prefetch(_ entries: [ListedEntry], in folder: URL, path: String, on server: RemoteServer) {
        var urls: [(URL, FilePathKey)] = []
        var bytes: Int64 = 0
        for entry in entries where entry.kind == .file {
            guard urls.count < Self.eagerFolderCount else { break }
            guard server.kind.isObjectStorage || entry.mode & 0o004 != 0,
                  entry.size >= 0, entry.size <= Self.eagerFileSize, entry.size <= Self.eagerFolderBytes - bytes else { continue }
            let url = folder.appending(path: entry.name)
            guard copies.isPlaceholder(url) else { continue }
            bytes += entry.size
            urls.append((url, FilePathKey(RemotePath.join(path, entry.name))))
        }
        guard !urls.isEmpty else { return }
        let id = UUID()
        eager[server.id, default: [:]][id] = Task {
            await self.fetchEagerly(urls)
            self.eager[server.id]?[id] = nil
        }
    }

    private func fetchEagerly(_ urls: [(URL, FilePathKey)]) async {
        await withTaskGroup(of: URL?.self) { group in
            var queue = urls[...]
            func next() -> Bool {
                guard !Task.isCancelled, let (url, path) = queue.popFirst() else { return false }
                group.addTask { (try? await self.fetchOne(url, eagerPath: path)) == true ? url : nil }
                return true
            }
            for _ in 0..<4 { _ = next() }
            var fetched: [URL] = []
            for await url in group {
                if let url { fetched.append(url) }
                if fetched.count >= 32 {
                    await Self.announce(fetched)
                    fetched.removeAll()
                }
                _ = next()
            }
            if !fetched.isEmpty { await Self.announce(fetched) }
        }
    }

    // MARK: - Fetching

    /// Fetches `urls` that are still placeholders (opening, previewing or copying them). Throws the first problem.
    package func fetch(_ urls: [URL]) async throws {
        var fetched: [URL] = []
        for url in urls where copies.isPlaceholder(url) {
            try Task.checkCancellation()
            if try await fetchOne(url) { fetched.append(url) }
        }
        if !fetched.isEmpty { await Self.announce(fetched) }
    }

    /// The selected files worth fetching right away, up to `limit` bytes in all.
    package func fetchSelection(_ urls: [URL], limit: Int64) async {
        var total: Int64 = 0
        var chosen: [URL] = []
        for url in urls where copies.isPlaceholder(url) {
            let size = max(0, Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0))
            let (nextTotal, overflow) = total.addingReportingOverflow(size)
            guard !overflow, nextTotal <= limit else { break }
            total = nextTotal
            chosen.append(url)
        }
        try? await fetch(chosen)
    }

    /// One placeholder, once (a second request waits for the first). True when it was fetched now.
    private func fetchOne(_ requested: URL, eagerPath: FilePathKey? = nil) async throws -> Bool {
        // Through a linked folder: the real one, in the same copy.
        let url = requested.deletingLastPathComponent().resolvingSymlinksInPath().appending(path: requested.lastPathComponent).lexicallyStandardized
        try Task.checkCancellation()
        guard let (server, top) = copies.server(containing: url), !closing.contains(server.id), copies.isPlaceholder(url),
              let path = copies.serverPath(of: url, top: top) else { return false }
        let mode = modes[url.path] ?? 0o600
        if let eagerPath {
            guard eagerPath == FilePathKey(path), server.kind.isObjectStorage || mode & 0o004 != 0 else { return false }
        }
        let key = top.path + path
        if let running = fetches.join(key) {
            try await join(running)
            return false
        }
        let copies = copies
        let request = fetches.request(key) {
            Task {
                try self.ensureCurrent(server, top: top, mapping: url, to: path)
                // Stopping (cancelling this task: a Stop, a disconnect) stops the download too.
                let stop = StopFlag()
                let staging = copies.root.appending(path: ".fetching", directoryHint: .isDirectory)
                try await withTaskCancellationHandler {
                    try await RemoteWriter.fetch(path, into: url, mode: mode, temporary: staging, shouldPlace: {
                        copies.server(containing: top)?.server == server && copies.matches(url, path: path, top: top)
                    }) { temp, limit in
                        let backend = try await self.serverBackends(server)
                        try self.ensureCurrent(server, top: top, mapping: url, to: path)
                        try await backend.download(path, to: temp, limit: limit, progress: { _ in }, stop: stop)
                    }
                } onCancel: {
                    stop.set()
                }
                try self.ensureCurrent(server, top: top, mapping: url, to: path)
            }
        }
        try await join(request)
        return true
    }

    private func join(_ request: CopyFetches.Request) async throws {
        try await CopyFetches.wait(for: request, finish: { fetches.finish(request) }, cancel: { await self.cancel(request) })
    }

    private func cancel(_ request: CopyFetches.Request) { fetches.cancel(request) }

    /// Makes everything at `urls` complete before it's copied out: placeholders fetched, and folders with all they
    /// hold (listed afresh, not just what's been browsed). Throws the first problem.
    package func prepareForCopying(_ urls: [URL]) async throws {
        guard !urls.contains(where: { copies.account(at: $0) != nil }) else { throw ObjectAccountPath.protected }
        try await CopyFetches.prepare(urls, holds: copies.contains, file: fetch, folder: { try await self.fetchTree($0) })
    }

    private func fetchTree(_ folder: URL, depth: Int = 0) async throws {
        guard depth < treeDepthLimit else { throw CocoaError(.fileReadCorruptFile) }
        invalidate(folder)
        try await update(folder)
        let contents = try readDirectory(folder)
        var files: [URL] = []
        for name in contents {
            try Task.checkCancellation()
            let item = folder.appending(path: name)
            var info = stat()
            guard lstat(item.path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            if info.st_mode & S_IFMT == S_IFLNK { continue }
            if info.st_mode & S_IFMT == S_IFDIR { try await fetchTree(item, depth: depth + 1) } else { files.append(item) }
        }
        try await fetch(files)
    }

    /// Stops reading into a server's copy and removes it (disconnecting, removing the server).
    package func discard(_ id: String) async {
        if let running = removals[id] { await running.value; return }
        closing.insert(id)
        listings.invalidate(under: copies.top(of: id).lexicallyStandardized.path)
        let task = Task {
            await self.drainAndRemove(id)
            self.removals[id] = nil
            self.closing.remove(id)
        }
        removals[id] = task
        await task.value
    }

    private func drainAndRemove(_ id: String) async {
        let top = copies.top(of: id).lexicallyStandardized.path
        let root = FilePathKey(top)
        let background = Array((eager.removeValue(forKey: id) ?? [:]).values)
        let fetching = fetches.tasks(under: top)
        let previewing = previews.tasks(under: top)
        previewing.forEach { $0.cancel() }
        background.forEach { $0.cancel() }
        fetching.forEach { $0.cancel() }
        for task in background { await task.value }
        for task in fetching { _ = try? await task.value }
        for task in listings.tasks(under: top) { _ = await task.result }
        for task in previewing { _ = try? await task.value }
        previews.forget(under: top)
        fetches.forget(under: top)
        listings.forget(under: top)
        unverifiedFolders.withLock { $0 = $0.filter { !root.contains($0) } }
        modes = modes.filter { !root.contains(FilePathKey($0.key)) }
        removeCopy(id)
    }

    // MARK: - Changes on the server

    /// The server's path for `url` and its server's ID; throws outside a server's copy.
    private func target(_ url: URL, selected: RemoteNameSnapshot? = nil) throws -> Target {
        guard let (server, top) = copies.server(containing: url), let path = copies.serverPath(of: url, top: top),
              !closing.contains(server.id) else { throw RemoteError.unknownServer }
        if let selected, !selected.matches(url, path: path, top: top) { throw CancellationError() }
        return (server, top, path)
    }

    private func ensureCurrent(_ server: RemoteServer, top: URL) throws {
        try Task.checkCancellation()
        guard !closing.contains(server.id), copies.server(containing: top)?.server == server else {
            throw CancellationError()
        }
    }

    /// The connection can still be current after a refresh has given this URL to another server name.
    private func ensureCurrent(_ server: RemoteServer, top: URL, mapping url: URL, to path: String) throws {
        try ensureCurrent(server, top: top)
        guard copies.matches(url, path: path, top: top) else { throw CancellationError() }
    }

    private func verifySpelling(_ approved: String, under top: URL) throws {
        guard copies.nameSnapshot.resolve(approved, under: top).utf8.elementsEqual(approved.utf8) else { throw CancellationError() }
    }

    fileprivate typealias Target = (server: RemoteServer, top: URL, path: String)

    /// Keep caller order. A sibling selection can be huge, so check only the ancestors on the same server.
    /// The server root can neither take part nor hide a selected child.
    private static func outermostTargets(_ items: [(URL, Target)]) -> [(URL, Target)] {
        var selected: [String: Set<String>] = [:]
        for (_, target) in items { selected[target.server.id, default: []].insert(target.path) }
        var emitted: [String: Set<String>] = [:]
        return items.filter { _, target in
            let id = target.server.id
            guard target.path != "/", emitted[id, default: []].insert(target.path).inserted else { return false }
            var parent = RemotePath.parent(target.path)
            while parent != "/" {
                if selected[id]?.contains(parent) == true { return false }
                parent = RemotePath.parent(parent)
            }
            return true
        }
    }

    private func publishBackend(_ folder: URL, expected: RemoteServer) async throws -> (SFTPBackend, String) {
        let (server, top, path) = try target(folder)
        guard expected == server, server.kind == .sftp else { throw CancellationError() }
        guard let backend = try await serverBackends(server) as? SFTPBackend else { throw RemoteError.unknownServer }
        try ensureCurrent(expected, top: top, mapping: folder, to: path)
        return (backend, path)
    }

    package func previewPublish(local: URL, folder: URL, expected: RemoteServer, hidden: Bool) async throws -> SFTPPublish {
        let (backend, path) = try await publishBackend(folder, expected: expected)
        let plan = try await backend.withClient { try SFTPPublish.scan(local: local, remote: path, server: expected, hidden: hidden, client: $0, stop: $1) }
        try ensureCurrent(expected, top: copies.top(of: expected.id), mapping: folder, to: path)
        return plan
    }

    package func publish(_ plan: SFTPPublish, folder: URL, expected: RemoteServer) async throws {
        let (backend, path) = try await publishBackend(folder, expected: expected)
        guard expected == plan.server, path.utf8.elementsEqual(plan.root.utf8) else { throw CancellationError() }
        do { try await backend.withClient { try plan.apply(client: $0, stop: $1) } }
        catch {
            if (try? ensureCurrent(expected, top: copies.top(of: expected.id))) != nil { await relist(folder) }
            throw error
        }
        try ensureCurrent(expected, top: copies.top(of: expected.id))
        await relist(folder)
    }

    private func withObject<Value: Sendable>(_ url: URL, expected: RemoteServer,
            _ action: @Sendable (any ObjectStorageBackend, String) async throws -> Value) async throws -> Value {
        let (server, top, path) = try target(url)
        guard server == expected else { throw CancellationError() }
        guard let backend = try await serverBackends(server) as? any ObjectStorageBackend else { throw RemoteError.unknownServer }
        try ensureCurrent(server, top: top, mapping: url, to: path)
        let result = try await action(backend, path)
        try ensureCurrent(server, top: top, mapping: url, to: path)
        return result
    }

    package func discardUpload(_ source: URL, into folder: URL, expected: RemoteServer, destination: String, journal: UploadJournal) async throws {
        try await withObject(folder, expected: expected) { backend, path in
            guard RemotePath.parent(destination) == path, RemotePath.name(destination) == source.lastPathComponent else { throw S3Error.changed }
            // The journal and the original key own the staged object even if the cached name was reused.
            try await backend.discardUpload(source, path: destination, journal: journal)
        }
    }

    package func downloadLink(for url: URL, expected: RemoteServer, expires: Int) async throws -> URL {
        try await withObject(url, expected: expected) { try await $0.downloadLink(for: $1, expires: expires) }
    }

    package func metadata(for url: URL, expected: RemoteServer) async throws -> ObjectMetadata {
        try await withObject(url, expected: expected) { try await $0.metadata(for: $1) }
    }

    package func revisions(for url: URL, expected: RemoteServer) async throws -> [ObjectRevision] {
        try await withObject(url, expected: expected) { try await $0.revisions(for: $1) }
    }

    package func restore(_ revision: ObjectRevision, at url: URL, server: RemoteServer, expected: ObjectMetadata) async throws {
        try await withObject(url, expected: server) { try await $0.restore(revision, path: $1, expected: expected) }
        await relist(url.deletingLastPathComponent())
    }

    /// Lists `folder` again now (after a change).
    private func relist(_ folder: URL, startingPath: String? = nil) async {
        invalidate(folder)
        try? await update(folder, startingPath: startingPath)
    }

    package nonisolated func needsReload(_ urls: [URL]) -> Bool {
        let folders = unverifiedFolders.withLock { $0 }
        return !folders.isEmpty && urls.contains { url in
            let path = FilePathKey(url)
            return folders.contains { $0.contains(path) }
        }
    }

    private struct ChangedFolder: Hashable {
        let url: URL
        let server: RemoteServer

        init(_ url: URL, on server: RemoteServer) {
            self.url = url.lexicallyStandardized
            self.server = server
        }
    }

    private func isCurrent(_ folder: ChangedFolder) -> Bool {
        !closing.contains(folder.server.id) && copies.server(containing: folder.url)?.server == folder.server
    }

    /// The caller records a parent just before its first write. Even a failed write can change the server.
    private func withChangedFolders(progress: RemoteChangeProgress,
                                    perform: (inout Set<ChangedFolder>) async throws -> Void) async throws {
        var parents: Set<ChangedFolder> = []
        do {
            try await perform(&parents)
        } catch {
            await reconcile(parents, progress: progress)
            throw error
        }
        await reconcile(parents, progress: progress)
    }

    /// Invalidate all affected trees before waiting for any listing. A failure inside a tree can leave some
    /// children gone even when the selected root survives. Keep the write and refresh outcomes separate.
    private func reconcile(_ folders: Set<ChangedFolder>, progress: RemoteChangeProgress) async {
        guard !folders.isEmpty else { return }
        progress.refreshing()
        for folder in folders where isCurrent(folder) { invalidate(folder.url) }
        for folder in folders {
            guard isCurrent(folder) else { continue }
            do {
                try await update(folder.url)
            } catch {
                guard isCurrent(folder) else { continue }
                _ = unverifiedFolders.withLock { $0.insert(FilePathKey(folder.url)) }
                progress.refreshFailed(error)
            }
        }
    }

    private func change(in folder: URL, on server: RemoteServer, progress: RemoteChangeProgress,
                        perform: () async throws -> Void) async throws {
        try progress.checkCancellation()
        progress.changing(count: 1)
        try await withChangedFolders(progress: progress) { parents in
            parents.insert(ChangedFolder(folder, on: server))
            try await perform()
            progress.confirmed()
        }
    }

    /// The names in `folder` on the server now (not as last listed); the copy is brought up to date too.
    package func names(in folder: URL, expected: RemoteServer? = nil, selected: RemoteNameSnapshot? = nil) async throws -> Set<String> {
        let (server, top, path) = try target(folder, selected: selected)
        if let expected, server != expected { throw CancellationError() }
        let backend = try await serverBackends(server)
        try ensureCurrent(server, top: top, mapping: folder, to: path)
        let names = Set(try await backend.list(path).map(\.name))
        try ensureCurrent(server, top: top, mapping: folder, to: path)
        await relist(folder)
        try ensureCurrent(server, top: top, mapping: folder, to: path)
        return names
    }

    package func clashes(for urls: [URL], in folder: URL, expected: RemoteServer, selected: RemoteUploadSelection) async throws -> [String] {
        let existing = try await names(in: folder, expected: expected, selected: selected.names)
        return try urls.compactMap { url in
            try Task.checkCancellation()
            return existing.firstIndex(of: url.lastPathComponent).map { existing[$0] }
        }
    }

    /// A new folder named `name` in `folder`; where it is in the copy.
    package func makeFolder(named name: String, in folder: URL, expected: RemoteServer? = nil,
                            selected: RemoteNameSnapshot? = nil,
                            progress: RemoteChangeProgress = RemoteChangeProgress()) async throws -> URL {
        let (server, _, _, newPath, backend) = try await newItem(named: name, in: folder, expected: expected, selected: selected)
        try await change(in: folder, on: server, progress: progress) {
            try await backend.makeFolder(newPath)
        }
        return folder.appending(path: name, directoryHint: .isDirectory)
    }

    /// An empty file named `name` in `folder`, made on the server; where it is in the copy. Written under a temporary
    /// name, then renamed into place: like any rename here, never over something that's there.
    package func makeFile(named name: String, in folder: URL, expected: RemoteServer? = nil,
                          selected: RemoteNameSnapshot? = nil,
                          progress: RemoteChangeProgress = RemoteChangeProgress()) async throws -> URL {
        let (server, top, path, newPath, backend) = try await newItem(named: name, in: folder, expected: expected, selected: selected)
        try await change(in: folder, on: server, progress: progress) {
            try await publishEmptyFile(name, at: newPath, in: path, server: server, top: top, backend: backend)
        }
        return folder.appending(path: name)
    }

    private func publishEmptyFile(_ name: String, at newPath: String, in path: String, server: RemoteServer,
                                  top: URL, backend: any RemoteBackend) async throws {
        let empty = FileManager.default.temporaryDirectory.appending(path: "strata-empty-\(UUID().uuidString)")
        try Data().write(to: empty, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: empty) }
        if let object = backend as? any ObjectStorageBackend {
            try await object.uploadObject(empty, path: newPath, journal: nil, mayReplace: false, stop: StopFlag(), progress: { _ in })
        } else if let publisher = backend as? any RemoteFilePublisher {
            try await publisher.publish(empty, to: newPath, mayReplace: false, stop: StopFlag(), progress: { _ in })
        } else {
            let stem = TransferEngine.fitting(name, maxBytes: 255 - 17)
            let temp = RemotePath.join(path, ".\(stem).strata-\(UUID().uuidString.prefix(8))")
            try await backend.upload(empty, to: temp, modified: nil, progress: { _ in }, stop: StopFlag())
            do {
                try ensureCurrent(server, top: top)
                try await backend.rename(temp, to: newPath)
            } catch {
                try? await backend.remove(temp)
                throw error
            }
        }
    }

    /// Where a new item named `name` goes in `folder` on its server, checked free just before it's made. A name that
    /// can't be used, a folder of a server other than `expected`, or a name already there is refused.
    private func newItem(named name: String, in folder: URL, expected: RemoteServer?, selected: RemoteNameSnapshot?) async throws
        -> (server: RemoteServer, top: URL, folderPath: String, path: String, backend: any RemoteBackend) {
        guard ContainerCopies.isSafeName(name) else { throw RemoteError.refused(String(localized: "That name can’t be used.")) }
        let (server, top, path) = try target(folder, selected: selected)
        if let expected, server != expected { throw CancellationError() }
        let newPath = RemotePath.join(path, name)
        if server.browsesBuckets { _ = try ObjectAccountPath(newPath, provider: server.kind, requiresObject: true) }
        let backend = try await serverBackends(server)
        try ensureCurrent(server, top: top, mapping: folder, to: path)
        if try await backend.exists(newPath) { throw RemoteError.exists(name) }
        try ensureCurrent(server, top: top, mapping: folder, to: path)
        return (server, top, path, newPath, backend)
    }

    /// Renames the item at `url` on the server; where it is in the copy now.
    package func rename(_ url: URL, to name: String, expected: RemoteServer? = nil,
                        selected: RemoteNameSnapshot? = nil,
                        progress: RemoteChangeProgress = RemoteChangeProgress()) async throws -> URL {
        guard ContainerCopies.isSafeName(name) else { throw RemoteError.refused(String(localized: "That name can’t be used.")) }
        let (server, top, path) = try target(url, selected: selected)
        if let expected, server != expected { throw CancellationError() }
        guard path != "/" else { throw RemoteError.refused(String(localized: "The server’s top folder can’t be renamed.")) }
        if server.browsesBuckets { _ = try ObjectAccountPath(path, provider: server.kind, requiresObject: true) }
        let backend = try await serverBackends(server)
        try ensureCurrent(server, top: top, mapping: url, to: path)
        let parent = url.deletingLastPathComponent()
        try await change(in: parent, on: server, progress: progress) {
            try await backend.rename(path, to: RemotePath.join(RemotePath.parent(path), name))
        }
        return parent.appending(path: name)
    }

    /// Deletes `urls` from the server (folders with everything in them). There's no Trash on a server.
    package func delete(_ urls: [URL], expected: [String: RemoteServer]? = nil, confirmedPaths: [FilePathKey]? = nil,
                        progress: RemoteChangeProgress = RemoteChangeProgress()) async throws {
        let removals = try urls.map { ($0, try target($0)) }
        if let confirmedPaths, !confirmedPaths.elementsEqual(removals, by: { $0 == FilePathKey($1.1.path) }) {
            throw CancellationError()
        }
        if let expected {
            guard removals.allSatisfy({ expected[$0.1.server.id] == $0.1.server }) else { throw CancellationError() }
        }
        guard removals.allSatisfy({ ![.ftp, .webdav].contains($0.1.server.kind) || $0.1.path != "/" }) else { throw POSIXError(.EPERM) }
        for (_, target) in removals where target.server.browsesBuckets {
            _ = try ObjectAccountPath(target.path, provider: target.server.kind, requiresObject: true)
        }
        let normalized = Self.outermostTargets(removals)
        try await withChangedFolders(progress: progress) { parents in
            for (index, item) in normalized.enumerated() {
                let (url, destination) = item
                let (server, top, path) = destination
                try progress.checkCancellation()
                progress.checkingRemoval(lastRoot: index == normalized.count - 1)
                try ensureCurrent(server, top: top, mapping: url, to: path)
                let backend = try await serverBackends(server)
                try ensureCurrent(server, top: top, mapping: url, to: path)
                // What it is (a folder, or a link to one) is the server's to say: a link goes, what it points to stays.
                parents.insert(ChangedFolder(url.deletingLastPathComponent(), on: server))
                try await backend.remove(path, progress: progress)
            }
        }
    }

    /// Moves items within one server into `folder`: a rename there, nothing downloaded. Items on another server are
    /// refused (they'd have to come through this Mac). Returns where they are in the copy now.
    package func move(_ urls: [URL], into folder: URL, expected: RemoteServer? = nil,
                      selected: RemoteNameSnapshot? = nil,
                      progress: RemoteChangeProgress = RemoteChangeProgress()) async throws -> [URL] {
        let (server, top, destination) = try target(folder, selected: selected)
        if let expected, server != expected { throw CancellationError() }
        let sources = try urls.map { ($0, try target($0, selected: selected)) }
        guard sources.allSatisfy({ $0.1.server.id == server.id }) else {
            throw RemoteError.refused(String(localized: "Items can only be moved within one server. Copy them to this Mac first."))
        }
        guard sources.allSatisfy({ $0.1.server == server }) else { throw CancellationError() }
        if server.browsesBuckets {
            let folder = try ObjectAccountPath(destination, provider: server.kind, requiresObject: false)
            for (_, target) in sources {
                try ObjectAccountPath(target.path, provider: target.server.kind, requiresObject: true).requireSameBucket(as: folder)
            }
        }
        let normalized = Self.outermostTargets(sources).filter { _, source in
            let path = source.path
            guard !FilePathKey(path).contains(FilePathKey(destination)) else { return false }
            return RemotePath.join(destination, RemotePath.name(path)) != path
        }
        guard !normalized.isEmpty else { return [] }
        try progress.checkCancellation()
        let backend = try await serverBackends(server)
        var moved: [URL] = []
        progress.changing(count: normalized.count)
        try await withChangedFolders(progress: progress) { parents in
            for (url, source) in normalized {
                try progress.checkCancellation()
                try ensureCurrent(server, top: top, mapping: folder, to: destination)
                try ensureCurrent(server, top: top, mapping: url, to: source.path)
                let path = source.path
                let newPath = RemotePath.join(destination, RemotePath.name(path))
                parents.insert(ChangedFolder(folder, on: server))
                parents.insert(ChangedFolder(url.deletingLastPathComponent(), on: server))
                try await backend.rename(path, to: newPath)
                progress.confirmed()
                moved.append(folder.appending(path: RemotePath.name(path)))
            }
        }
        return moved
    }

    /// Resolve every source and destination before preparing a provider or sending the first byte.
    /// A plan carries only this selection, so a transfer needn't keep every listing in memory.
    package nonisolated struct Upload: Sendable {
        package nonisolated struct Item: Sendable {
            package let source: URL
            package let destination: String
            package let mayReplace: Bool
            fileprivate let origin: Target?
            package var isRemote: Bool { origin != nil }
        }

        fileprivate let folder: URL
        fileprivate let output: Target
        fileprivate let savedFolder: String?
        package let items: [Item]
        package let usesRelay: Bool

        fileprivate init(folder: URL, output: Target, savedFolder: String?, items: [Item]) {
            self.folder = folder
            self.output = output
            self.savedFolder = savedFolder
            self.items = items
            usesRelay = items.contains(where: \.isRemote)
        }

        package var single: Item? { items.count == 1 ? items.first : nil }
        package func individually() -> some Sequence<Upload> {
            items.lazy.map { Upload(folder: folder, output: output, savedFolder: savedFolder, items: [$0]) }
        }
    }

    package func planUpload(_ sources: [URL], into folder: URL, skipping: Set<String>, replacing: Set<String>,
                            expected: RemoteServer?, selected: RemoteUploadSelection? = nil, resumingAt savedPath: String? = nil) throws -> Upload {
        let output = try target(folder, selected: selected?.names)
        if let expected, output.server != expected { throw CancellationError() }
        // The user can resume before the first listing. The ticket supplies the server spelling.
        // Any known spelling must still agree, including after connecting.
        let savedFolder = savedPath.map(RemotePath.parent)
        if let savedFolder {
            guard savedFolder == output.path, sources.count == 1, output.server.kind.isObjectStorage else { throw S3Error.changed }
            try verifySpelling(savedFolder, under: output.top)
        }
        let path = savedFolder ?? output.path
        if output.server.browsesBuckets {
            _ = try ObjectAccountPath(path, provider: output.server.kind, requiresObject: false)
        }
        var names = Set<String>()
        let items = try sources.compactMap { url -> Upload.Item? in
            try Task.checkCancellation()
            guard !skipping.contains(url.lastPathComponent) else { return nil }
            guard url.isFileURL else { throw POSIXError(.EINVAL) }
            let input = copies.contains(url) ? try target(url, selected: selected?.names) : nil
            if let input, let selected, selected.servers[input.server.id] != input.server { throw CancellationError() }
            let name = input.map { RemotePath.name($0.path) } ?? url.lastPathComponent
            guard ContainerCopies.isSafeName(name) else { throw POSIXError(.EINVAL) }
            guard names.insert(name).inserted else { throw RemoteError.exists(name) }
            let destination = try uploadDestination(name, in: path, top: output.top, replacing: replacing)
            if let savedPath, !destination.path.utf8.elementsEqual(savedPath.utf8) { throw S3Error.changed }
            if let input { try validateRelay(from: input, to: destination.path, on: output.server) }
            return Upload.Item(source: url, destination: destination.path, mayReplace: destination.mayReplace, origin: input)
        }
        return Upload(folder: folder, output: output, savedFolder: savedFolder, items: items)
    }

    private func validateRelay(from input: Target, to targetPath: String, on expected: RemoteServer) throws {
        guard input.path != "/" else { throw POSIXError(.EINVAL) }
        if input.server.browsesBuckets { _ = try ObjectAccountPath(input.path, provider: input.server.kind, requiresObject: true) }
        if expected.browsesBuckets { _ = try ObjectAccountPath(targetPath, provider: expected.kind, requiresObject: true) }
        if input.server.containsCopyDestination(source: input.path, destination: targetPath, on: expected) {
            throw POSIXError(.EINVAL)
        }
    }

    private func validateFolder(_ plan: Upload) throws {
        let output = plan.output
        if let saved = plan.savedFolder {
            try ensureCurrent(output.server, top: output.top)
            try verifySpelling(saved, under: output.top)
        } else {
            try ensureCurrent(output.server, top: output.top, mapping: plan.folder, to: output.path)
        }
    }

    private func validate(_ item: Upload.Item, in plan: Upload) throws {
        try validateFolder(plan)
        if let input = item.origin {
            try ensureCurrent(input.server, top: input.top, mapping: item.source, to: input.path)
        }
        if item.mayReplace { try verifySpelling(item.destination, under: plan.output.top) }
    }

    package func validateUpload(_ plan: Upload) throws {
        for item in plan.items { try validate(item, in: plan) }
    }

    func relay(_ url: URL, from expectedSource: RemoteServer, into folder: URL, expected: RemoteServer,
               replacing: Set<String>, stop: StopFlag, progress: @escaping @Sendable (Int64) -> Void) async throws -> URL? {
        let plan = try planUpload([url], into: folder, skipping: [], replacing: replacing, expected: expected)
        guard plan.single?.origin?.server == expectedSource else { throw CancellationError() }
        return try await relay(plan, stop: stop, progress: progress)
    }

    /// Returns nil for injected providers without streaming support, before changing any destination.
    package func relay(_ plan: Upload, stop: StopFlag, progress: @escaping @Sendable (Int64) -> Void) async throws -> URL? {
        guard let item = plan.single, let input = item.origin else { throw POSIXError(.EINVAL) }
        let output = plan.output, folder = plan.folder
        try validate(item, in: plan)
        guard let source = try await serverBackends(input.server) as? any RemoteRelaySource,
              let destination = try await serverBackends(output.server) as? any RemoteRelayDestination else {
            try validate(item, in: plan)
            return nil
        }
        let relay = RemoteRelay(source: source, destination: destination, stop: stop, validate: {
            try await self.validate(item, in: plan)
        }, progress: progress)
        do { try await relay.copy(input.path, to: item.destination, replacing: item.mayReplace, bytes: Counter()) }
        catch {
            if (try? ensureCurrent(output.server, top: output.top)) != nil { await relist(folder) }
            throw error
        }
        try ensureCurrent(output.server, top: output.top)
        await relist(folder)
        return folder.appending(path: item.source.lastPathComponent)
    }

    /// The decision carries the spelling the server reported when it asked. A later listing can have
    /// the same name in Swift and still describe a different item on that server.
    private func uploadDestination(_ name: String, in folder: String, top: URL, replacing: Set<String>) throws -> (path: String, mayReplace: Bool) {
        let requested = RemotePath.join(folder, name)
        guard let index = replacing.firstIndex(of: name) else { return (requested, false) }
        let approved = RemotePath.join(folder, replacing[index])
        try verifySpelling(approved, under: top)
        return (approved, true)
    }

    /// Copies `sources` (files and folders on this Mac) into `folder` on the server. Items named in `skipping` are left
    /// out. Only names in `replacing` can replace a file or merge with an existing folder. `progress` gets the bytes
    /// sent so far. Returns where the items are in the copy.
    func upload(_ sources: [URL], into folder: URL, skipping: Set<String> = [], replacing: Set<String> = [],
                expected: RemoteServer? = nil, stop: StopFlag, journal: UploadJournal? = nil,
                progress: @escaping @Sendable (Int64) -> Void) async throws -> [URL] {
        let plan = try planUpload(sources, into: folder, skipping: skipping, replacing: replacing, expected: expected)
        return try await upload(plan, stop: stop, journal: journal, progress: progress)
    }

    package func upload(_ plan: Upload, stop: StopFlag, journal: UploadJournal? = nil,
                        progress: @escaping @Sendable (Int64) -> Void) async throws -> [URL] {
        guard !plan.items.isEmpty else { return [] }
        let (server, top, _) = plan.output, folder = plan.folder
        try validateFolder(plan)
        let backend = try await serverBackends(server)
        let sent = Counter()
        var placed: [URL] = []
        do {
            try validateUpload(plan)
            for (index, item) in plan.items.enumerated() {
                if stop.isSet { throw SFTPError.stopped }
                if index > 0 { try validate(item, in: plan) }
                try await send(item.source, to: item.destination, server: server, top: top, backend: backend, stop: stop,
                               journal: journal, mayReplace: item.mayReplace, sent: sent, progress: progress)
                placed.append(folder.appending(path: item.source.lastPathComponent))
            }
        } catch {
            if (try? ensureCurrent(server, top: top)) != nil { await relist(folder, startingPath: plan.savedFolder) }
            throw error
        }
        if (try? ensureCurrent(server, top: top)) != nil { await relist(folder, startingPath: plan.savedFolder) }
        return placed
    }

    private func send(_ source: URL, to path: String, server: RemoteServer, top: URL, backend: any RemoteBackend, stop: StopFlag, journal: UploadJournal?, mayReplace: Bool, sent: Counter,
                      progress: @escaping @Sendable (Int64) -> Void) async throws {
        try ensureCurrent(server, top: top)
        var info = stat()
        // Links aren't followed: what a link points to may be anywhere on this Mac.
        guard lstat(source.path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        if let expected = journal?.expectedSource, UploadFingerprint(info) != expected { throw S3Error.changed }
        switch info.st_mode & S_IFMT {
        case S_IFDIR:
            // Merged into a folder that's there; never into a link (it could lead anywhere on the server) or a file.
            switch try await backend.kind(of: path) {
            case nil:
                try ensureCurrent(server, top: top)
                try await backend.makeFolder(path)
            case .folder where mayReplace: break
            case .folder: throw RemoteError.exists(RemotePath.name(path))
            default:
                throw RemoteError.refused(String(localized: "“\(RemotePath.name(path))” on the server isn’t a folder, so “\(source.lastPathComponent)” can’t go into it.",
                                                 comment: "A name on the server, then the folder being copied"))
            }
            let children = try FileManager.default.contentsOfDirectory(atPath: source.path)
            for name in children.sorted() where ContainerCopies.isSafeName(name) {
                if stop.isSet { throw SFTPError.stopped }
                try await send(source.appending(path: name), to: RemotePath.join(path, name), server: server, top: top, backend: backend, stop: stop, journal: journal, mayReplace: mayReplace, sent: sent, progress: progress)
            }
        case S_IFREG:
            try ensureCurrent(server, top: top)
            let before = sent.value
            let report: @Sendable (Int64) -> Void = { done in progress(before.saturatingAdd(done)) }
            if let publisher = backend as? any RemoteFilePublisher {
                try await publisher.publish(source, to: path, mayReplace: mayReplace, stop: stop, progress: report)
            } else if let destination = backend as? any ObjectStorageBackend {
                try await destination.uploadObject(source, path: path, journal: journal, mayReplace: mayReplace, stop: stop, progress: report)
            } else {
                let modified = (try? source.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                try await backend.upload(source, to: path, modified: modified, progress: report, stop: stop)
            }
            sent.add(max(0, Int64(info.st_size)))
            progress(sent.value)
        default:
            return
        }
    }

    // MARK: - Notifications

    @MainActor private static func announce(_ urls: [URL]) {
        NotificationCenter.default.post(name: .containerFilesFetched, object: urls)
    }

    @MainActor private static func report(_ error: Error, folder: URL, copyRoot: String) {
        guard !Task.isCancelled else { return }
        NotificationCenter.default.post(name: .containerCopyProblem, object: nil,
                                        userInfo: ["folder": folder, "message": message(for: error), "copyRoot": copyRoot])
    }

    /// What went wrong, in a sentence.
    package nonisolated static func message(for error: Error) -> String {
        if let error = error as? LocalizedError, let description = error.errorDescription {
            return [description, error.recoverySuggestion].compactMap { $0 }.joined(separator: "\n")
        }
        return error.localizedDescription
    }
}

/// Bytes sent, across nested calls.
package nonisolated final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var total: Int64 = 0

    package init() {}

    package var value: Int64 { lock.withLock { total } }
    package func add(_ bytes: Int64) { lock.withLock { total = total.saturatingAdd(bytes) } }
    package func set(_ bytes: Int64) { lock.withLock { total = bytes } }
}

/// Writes fetched files into a copy the safe way: into a private temporary file first, then over the placeholder
/// (never through a link), readable but read-only, marked as downloaded, with the server's date.
package nonisolated enum RemoteWriter {
    /// Downloads with `download` (given a temporary file to fill) and puts the result at `url` if the placeholder is
    /// still there.
    package static func fetch(_ path: String, into url: URL, mode: UInt32,
                      temporary: URL,
                      shouldPlace: () -> Bool = { true },
                      download: (URL, Int64) async throws -> Void) async throws {
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let temp = temporary.appending(path: UUID().uuidString)
        defer { unlink(temp.path) }
        // Its date was the server's when it was listed.
        var placeholder = stat(), parentBefore = stat()
        guard lstat(url.deletingLastPathComponent().path, &parentBefore) == 0, parentBefore.st_mode & S_IFMT == S_IFDIR,
              lstat(url.path, &placeholder) == 0, placeholder.st_mode & S_IFMT == S_IFREG,
              ContainerCopies.isPlaceholderMode(placeholder.st_mode) else { return }
        let expectedParent = FileIdentity.from(parentBefore)
        let expectedPlaceholder = FileIdentity.from(placeholder)
        // No more than it was listed with: a server can't fill the disk by sending without end.
        try await download(temp, Int64(placeholder.st_size))
        guard shouldPlace() else { return }
        let name = RemotePath.name(path)
        guard name == url.lastPathComponent, CopyWriter.acceptsName(name) else { throw CocoaError(.fileWriteInvalidFileName) }
        try place(temp, at: url, name: name, mode: mode, modified: placeholder.st_mtimespec,
                  placeholder: expectedPlaceholder, parent: expectedParent)
    }

    private static func place(_ temp: URL, at url: URL, name: String, mode: UInt32, modified: timespec,
                              placeholder: FileIdentity, parent: FileIdentity) throws {
        let file = open(temp.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard file >= 0 else { throw CocoaError(.fileReadUnknown) }
        defer { close(file) }
        try CopyWriter.markDownloaded(file)
        fchmod(file, mode_t(CopyWriter.readable(mode)))
        var times = [modified, modified]
        futimens(file, &times)
        let folder = open(url.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard folder >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { close(folder) }
        var folderInfo = stat()
        guard fstat(folder, &folderInfo) == 0, FileIdentity.from(folderInfo) == parent else { return }
        let tempFolder = open(temp.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard tempFolder >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { close(tempFolder) }
        // Only over the placeholder: if the folder was listed again meanwhile and it's something else now, leave that.
        var info = stat()
        guard fstatat(folder, url.lastPathComponent, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFREG,
              ContainerCopies.isPlaceholderMode(info.st_mode), FileIdentity.from(info) == placeholder else { return }
        guard renameat(tempFolder, temp.lastPathComponent, folder, name) == 0 else { throw CocoaError(.fileWriteUnknown) }
        CopyWriter.restoreTimes(folder)
    }
}

extension RemoteFiles {
    /// Metadata only. Apply on this actor so the copy and the names it represents change together.
    package func previewFolder(_ folder: URL) async throws {
        try Task.checkCancellation()
        let real = await RealPath.of(folder).lexicallyStandardized
        if real == copies.root.lexicallyStandardized { return }
        guard let (server, top) = copies.server(containing: real), let path = copies.serverPath(of: real, top: top),
              !closing.contains(server.id) else { throw CancellationError() }
        if server.browsesBuckets, path == "/" { throw ObjectAccountPath.protected }
        let chosen = try await ChosenFile.choose(real)
        let key = real.path
        let request = previews.request(key) {
            Task {
                var acquired: (any RemoteBackend)?
                do {
                    try self.ensureCurrent(server, top: top, mapping: real, to: path)
                    let backend = try await self.serverBackends(server)
                    acquired = backend
                    try self.ensureCurrent(server, top: top, mapping: real, to: path)
                    let entries = try await backend.list(path)
                    try self.ensureCurrent(server, top: top, mapping: real, to: path)
                    guard entries.count <= CopyProviders.previewEntryLimit else { throw CocoaError(.fileReadTooLarge) }
                    try chosen.withParent { _, _, _ in }
                    try self.applyListing(entries, in: real, path: path, top: top, expected: chosen.identity)
                } catch {
                    if case SFTPError.stoppedAnswering = error, let acquired { await self.retire(server.id, acquired) }
                    throw error
                }
            }
        }
        defer { previews.finish(request) }
        try await withTaskCancellationHandler {
            try await request.task.value
            try Task.checkCancellation()
        } onCancel: {
            Task { await self.cancelPreview(request) }
        }
    }

    private func cancelPreview(_ request: CopyFetches.Request) { previews.cancel(request) }
}
