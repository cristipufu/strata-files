import Foundation
import StrataSupport

/// An embedded preview waits for its own selection. The containing folder's cloud metadata may still be loading.
@MainActor final class PreviewAvailability {
    typealias Read = @Sendable (FileEntry) async -> Bool
    private let read: Read
    private(set) var task: Task<Void, Never>?

    init(read: @escaping Read = PreviewAvailability.isLocal) { self.read = read }
    isolated deinit { task?.cancel() }

    func check(_ entry: FileEntry, then apply: @escaping (Bool) -> Void) {
        let previous = task
        let read = read
        task = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let available = await read(entry)
            guard !Task.isCancelled, let self else { return }
            task = nil
            apply(available)
        }
        previous?.cancel()
    }

    func cancel() {
        let previous = task
        task = nil
        previous?.cancel()
    }

    nonisolated static func isLocal(_ entry: FileEntry) async -> Bool {
        await OwnThread.runUnlessCancelled { isLocalOnDisk(entry) } == true
    }

    nonisolated static func isLocalOnDisk(_ entry: FileEntry) -> Bool {
        DatalessFile.withoutMaterializing {
            guard DatalessFile.materializesNothing, entry.url.isFileURL, !entry.isSymlink else { return false }
            var info = stat()
            guard lstat(entry.url.path, &info) == 0, !DatalessFile.isDataless(info),
                  entry.matchesForReading(.from(info)) else { return false }
            return info.st_mode & S_IFMT == (entry.isDirectory ? S_IFDIR : S_IFREG)
        }
    }
}
