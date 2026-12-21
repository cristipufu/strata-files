import Foundation
import StrataSupport
import UniformTypeIdentifiers

/// Small facts shown under icons, read off the main thread: a folder's item count, an image's pixel size.
@MainActor final class ItemInfoLoader {
    struct Key: Hashable {
        let path: FilePathKey
        let showHidden: Bool
    }

    /// A listing and a direct lookup can spell a folder URL differently. The key already identifies the
    /// normalized path and visibility setting. Only reuse work for the same item and content revision there.
    private struct Revision: Equatable {
        let fileNumber: UInt64?
        let created: Date?
        let modified: Date?
        let size: Int64?
        let isFolder: Bool
        let type: UTType?

        init(_ entry: FileEntry) {
            fileNumber = entry.fileNumber
            created = entry.created
            modified = entry.modified
            size = entry.size
            isFolder = entry.isFolder
            type = entry.contentType
        }
    }

    private var cache: [Key: (revision: Revision, text: String)] = [:]
    private(set) var tasks: [Key: Task<Void, Never>] = [:]
    private var waiters: [Key: [Int: (String) -> Void]] = [:]
    private var pending: [Key: (revision: Revision, id: Int)] = [:]
    private let reads = ReadQueue(limit: 4)
    private var nextID = 0
    let copies: CopyProviders
    private let cloud: CloudStore
    let containerStore: ContainerStore
    private let mediaReader: MediaInfoLoader.Reader
    private let isDataless: @Sendable (URL) -> Bool

    init(copies: CopyProviders, cloud: CloudStore, containerStore: ContainerStore, mediaReader: @escaping MediaInfoLoader.Reader = MediaInfoLoader.read,
         isDataless: @escaping @Sendable (URL) -> Bool = ItemInfoLoader.isOnlyInTheCloud) {
        self.copies = copies
        self.cloud = cloud
        self.containerStore = containerStore
        self.mediaReader = mediaReader
        self.isDataless = isDataless
    }

    isolated deinit {
        reads.cancelWaiting()
        tasks.values.forEach { $0.cancel() }
    }

    final class Ticket {
        fileprivate let key: Key
        fileprivate let id: Int
        fileprivate init(key: Key, id: Int) {
            self.key = key
            self.id = id
        }
    }

    /// The text to show right away: a file's size, or a cached count/dimension. Nil means "ask `request`".
    func immediate(_ entry: FileEntry, showHidden: Bool) -> String? {
        // A container says whether it runs (its folder only holds what's been browsed, so no count).
        if entry.isDirectory, let (source, top) = copies.containerCopies.copy(containing: entry.url),
           top.lexicallyStandardized == entry.url.lexicallyStandardized {
            return switch containerStore.container(id: source.id)?.state {
            case .running?: String(localized: "Running", comment: "Container state")
            case .paused?: String(localized: "Paused", comment: "Container state")
            case .restarting?: String(localized: "Restarting", comment: "Container state")
            default: String(localized: "Not Running", comment: "Container state: stopped, exited or created")
            }
        }
        guard needsLoading(entry) else {
            return entry.isDirectory ? nil : entry.size.map(Format.bytes)
        }
        let cached = cache[Key(path: FilePathKey(entry.locationKey), showHidden: showHidden)]
        return cached?.revision == Revision(entry) ? cached?.text : nil
    }

    func needsLoading(_ entry: FileEntry) -> Bool {
        guard !cloud.awaitsDownload(entry.locationKey), Self.canLoad(entry, copies: copies) else {
            invalidate(path: entry.locationKey)
            return false
        }
        return true
    }

    nonisolated static func canLoad(_ entry: FileEntry, copies: CopyProviders) -> Bool {
        if entry.isFolder { return !entry.isSymlink && !entry.isVolume && !copies.contains(entry.url) }
        // A container's image not fetched yet: its size for now, its dimensions once it's here (not cached meanwhile).
        if copies.isPlaceholder(entry.url) { return false }
        return entry.contentType?.conforms(to: .audio) != true && MediaInfoLoader.canRead(entry, copies: copies)
    }

    func invalidate(path: String) {
        let path = FilePathKey(path)
        for hidden in [false, true] {
            let key = Key(path: path, showHidden: hidden)
            cache[key] = nil
            cancel(key)
        }
    }

    private func cancel(_ key: Key) {
        waiters[key] = nil
        if let job = pending.removeValue(forKey: key) { reads.cancel(job.id) }
        tasks.removeValue(forKey: key)?.cancel()
    }

    func request(_ entry: FileEntry, showHidden: Bool, completion: @escaping (String) -> Void) -> Ticket? {
        guard needsLoading(entry) else { return nil }
        let key = Key(path: FilePathKey(entry.locationKey), showHidden: showHidden)
        let revision = Revision(entry)
        if let job = pending[key], job.revision != revision { cancel(key) }
        if let cached = cache[key], cached.revision == revision {
            completion(cached.text)
            return nil
        }
        nextID += 1
        let ticket = Ticket(key: key, id: nextID)
        waiters[key, default: [:]][ticket.id] = completion
        if pending[key] == nil {
            let isFolder = entry.isFolder
            let fallback = isFolder ? nil : entry.size.map(Format.bytes)
            let generation = ticket.id
            pending[key] = (revision, generation)
            let copies = copies, cloud = cloud, mediaReader = mediaReader, isDataless = isDataless, reads = reads
            reads.enqueue(generation) { [weak self] in
                guard let self else { reads.finish(generation); return }
                self.tasks[key] = Task { [weak self] in
                    // Cancelling cannot interrupt every native read. Keep its slot until the reader returns.
                    defer { reads.finish(generation) }
                    guard !Task.isCancelled else { return }
                    guard !cloud.awaitsDownload(entry.locationKey), Self.canLoad(entry, copies: copies) else {
                        guard let self else { return }
                        _ = needsLoading(entry)
                        drop(key, generation: generation)
                        return
                    }
                    let loaded = await Self.load(entry, isFolder: isFolder, showHidden: showHidden, mediaReader: mediaReader,
                                                 isDataless: isDataless)
                    guard let self, !Task.isCancelled, pending[key]?.id == generation else { return }
                    guard needsLoading(entry) else {
                        drop(key, generation: generation)
                        return
                    }
                    finish(key, generation: generation, loaded.text ?? fallback ?? "", keeping: loaded.isComplete)
                }
            }
        }
        return ticket
    }

    func cancel(_ ticket: Ticket?) {
        guard let ticket else { return }
        waiters[ticket.key]?[ticket.id] = nil
        if waiters[ticket.key]?.isEmpty == true { cancel(ticket.key) }
    }

    private func drop(_ key: Key, generation: Int) {
        guard pending[key]?.id == generation else { return }
        pending[key] = nil
        tasks[key] = nil
        waiters[key] = nil
    }

    private func finish(_ key: Key, generation: Int, _ text: String, keeping: Bool) {
        guard let job = pending[key], job.id == generation else { return }
        pending[key] = nil
        tasks[key] = nil
        if keeping { cache[key] = (job.revision, text) }
        if cache.count > 20000 { cache.removeAll(keepingCapacity: true) }
        for callback in (waiters.removeValue(forKey: key) ?? [:]).values { callback(text) }
    }

    @concurrent
    private nonisolated static func load(_ entry: FileEntry, isFolder: Bool, showHidden: Bool,
                                         mediaReader: @escaping MediaInfoLoader.Reader,
                                         isDataless: @Sendable (URL) -> Bool) async -> (text: String?, isComplete: Bool) {
        guard !Task.isCancelled, !isDataless(entry.url) else { return (nil, false) }
        let text: String?
        if isFolder {
            guard let count = await entry.localChildCount(showHidden: showHidden) else { return (nil, false) }
            text = String(localized: "\(count) items", comment: "plural")
        } else {
            guard let media = await mediaReader(entry) else { return (nil, false) }
            text = media.dimensions
        }
        guard !Task.isCancelled, !isDataless(entry.url) else { return (nil, false) }
        return (text, true)
    }

    nonisolated static func isOnlyInTheCloud(_ url: URL) -> Bool { DatalessFile.isDataless(url.path) }
}
