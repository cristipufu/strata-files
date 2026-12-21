import Foundation
import UniformTypeIdentifiers

/// Only requested columns read media. Limit concurrent readers, reuse snapshots, and discard work on navigation.
@MainActor final class MediaInfoLoader {
    typealias Reader = @Sendable (FileEntry) async -> MediaInfo?
    static let read: Reader = { entry in
        await MediaInfo.read(entry.url, contentType: entry.contentType, matching: entry.matchesForReading)
    }

    var onUpdate: ((FileEntry) -> Void)?
    private var cache: [FileEntry: MediaInfo] = [:]
    private var requests: [FileEntry: Int] = [:]
    private(set) var tasks: [FileEntry: Task<Void, Never>] = [:]
    private let reads = ReadQueue(limit: 4)
    private var nextRequest = 0
    private let reader: Reader
    private let copies: CopyProviders
    private let cloud: CloudStore

    init(copies: CopyProviders, cloud: CloudStore, reader: @escaping Reader = MediaInfoLoader.read) {
        self.copies = copies
        self.cloud = cloud
        self.reader = reader
    }

    isolated deinit { cancelPending() }

    func cached(_ entry: FileEntry) -> MediaInfo? {
        guard canRead(entry) else { invalidate(entry); return nil }
        return cache[entry]
    }

    func canRead(_ entry: FileEntry) -> Bool {
        !cloud.awaitsDownload(entry.locationKey) && Self.canRead(entry, copies: copies)
    }

    nonisolated static func canRead(_ entry: FileEntry, copies: CopyProviders) -> Bool {
        entry.isRegular && !entry.isSymlink && !copies.isPlaceholder(entry.url)
            && (entry.contentType?.conforms(to: .image) == true || entry.contentType?.conforms(to: .audiovisualContent) == true)
    }

    func request(_ entry: FileEntry) {
        guard canRead(entry) else { invalidate(entry); return }
        guard cache[entry] == nil, requests[entry] == nil else { return }
        nextRequest += 1
        let id = nextRequest
        requests[entry] = id
        reads.enqueue(id) { [weak self] in self?.start(entry, id: id) }
    }

    func invalidate(_ entry: FileEntry) {
        cache[entry] = nil
        if let id = requests.removeValue(forKey: entry) { reads.cancel(id) }
        tasks.removeValue(forKey: entry)?.cancel()
    }

    func cancelPending() {
        reads.cancelWaiting()
        let previous = tasks.values
        tasks.removeAll()
        requests.removeAll()
        cache.removeAll()
        for task in previous { task.cancel() }
    }

    private func start(_ entry: FileEntry, id: Int) {
        guard canRead(entry) else {
            requests[entry] = nil
            reads.finish(id)
            return
        }
        let reader = reader, reads = reads
        tasks[entry] = Task { [weak self] in
            // A cancelled reader may still be busy. Its slot belongs to it until it actually returns.
            defer { reads.finish(id) }
            guard !Task.isCancelled else { return }
            let info = self?.canRead(entry) == true ? await reader(entry) : nil
            guard let self, !Task.isCancelled, requests[entry] == id else { return }
            tasks[entry] = nil
            requests[entry] = nil
            if let info, canRead(entry) {
                cache[entry] = info
                onUpdate?(entry)
            }
        }
    }
}
