import Foundation
import Synchronization

// Only the request's current OwnThread read touches the enumerator. Cancellation changes its separate flag; it
// never closes an enumerator under a read that a sleeping disk may still hold.
nonisolated final class DirectoryEnumeration: @unchecked Sendable {
    typealias Describe = @Sendable (URL) -> FileEntry?
    private static let firstBatchSize = 256
    private static let maximumBatchSize = 8192
    private let cancelled = Mutex(false)
    private let folder: URL
    private let directories: [URL]
    private let options: FileManager.DirectoryEnumerationOptions
    private let limit: Int
    private let describe: Describe
    private var current = 0
    private var examined = 0
    private var iterator: FileManager.DirectoryEnumerator?
    private var failure: Error?
    private var batchSize = firstBatchSize
    private var listed: [FilePathKey: FileEntry] = [:]

    /// More than `limit` items fail the read.
    init(_ requested: URL, showHidden: Bool, applications: ApplicationsFolders, limit: Int = .max,
         describe: @escaping Describe = { FileEntry(url: $0) }) {
        // Follow a symlink or Finder alias. FileManager will not list the link itself.
        folder = FileEntry.openedFolder(requested)
        ArchiveCache.rememberLocation(of: folder)
        directories = applications.directories(for: folder)
        options = showHidden ? [.skipsSubdirectoryDescendants, .skipsPackageDescendants]
            : [.skipsSubdirectoryDescendants, .skipsPackageDescendants, .skipsHiddenFiles]
        self.limit = limit
        self.describe = describe
    }

    var isCancelled: Bool { cancelled.withLock { $0 } }

    func cancel() { cancelled.withLock { $0 = true } }

    func next() throws -> DirectoryLoader.Batch {
        var entries: [FileEntry] = []
        while current < directories.count {
            if isCancelled { throw CancellationError() }
            if iterator == nil {
                failure = nil
                iterator = FileManager.default.enumerator(at: directories[current], includingPropertiesForKeys: FileEntry.resourceKeys,
                    options: options, errorHandler: { [weak self] _, error in self?.failure = error; return false })
                if iterator == nil {
                    if current == 0 { throw CocoaError(.fileReadNoPermission) }
                    current += 1; continue
                }
            }
            let item = try autoreleasepool { () throws -> (exists: Bool, entry: FileEntry?) in
                guard let url = iterator?.nextObject() as? URL else { return (false, nil) }
                guard examined < limit else { throw CocoaError(.fileReadTooLarge) }
                examined += 1
                return (true, describe(url))
            }
            if !item.exists {
                if let failure, current == 0 { throw failure }
                iterator = nil; current += 1
                continue
            }
            guard let entry = item.entry else { continue }
            guard try isFirstListing(of: entry) else { continue }
            entries.append(entry)
            if entries.count == batchSize {
                batchSize = min(batchSize * 2, Self.maximumBatchSize)
                return DirectoryLoader.Batch(folder: folder, entries: entries, complete: false)
            }
        }
        listed = [:]
        return DirectoryLoader.Batch(folder: folder, entries: entries, complete: true)
    }

    /// The kernel can repeat a row across any two batches. Only an identical, still-current row may be skipped.
    private func isFirstListing(of entry: FileEntry) throws -> Bool {
        let key = FilePathKey(entry.locationKey)
        guard let prior = listed[key] else {
            listed[key] = entry
            return true
        }
        guard entry == prior, let number = entry.fileNumber, number != 0,
              let current = FileIdentity.read(entry.url.path), entry.matchesForReading(current)
        else { throw CocoaError(.coderReadCorrupt) }
        return false
    }
}
