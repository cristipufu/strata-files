import Foundation
import StrataModel
import StrataSupport

/// A window's copy providers and every queued transfer using them share a staging area. A shared
/// directory lock keeps the sources of active, paused and retryable jobs available across app instances.
@MainActor package final class PromisedDropFolders {
    private struct Preparation {
        let sequence: Int
        let task: Task<Void, Never>
        var folder: URL?
    }

    private static let recentDragLimit = 8
    package nonisolated let root: URL
    private var preparations: [Preparation] = []
    private var session: FileHandle?

    package nonisolated init(root: URL) { self.root = root }

    isolated deinit { for preparation in preparations { preparation.task.cancel() } }

    /// AppKit needs the destination during the drop callback. Make it during validation instead.
    @discardableResult package func prepare(for sequence: Int) -> Task<Void, Never> {
        if let preparation = preparations.first(where: { $0.sequence == sequence }) { return preparation.task }
        let task = Task { [weak self, root] in
            guard !Task.isCancelled else { return }
            let created = await Self.make(in: root)
            guard let self, !Task.isCancelled, let index = preparations.firstIndex(where: { $0.sequence == sequence }) else { return }
            guard let created else {
                preparations.remove(at: index)
                return
            }
            session = created.lease
            preparations[index].folder = created.folder
        }
        preparations.append(Preparation(sequence: sequence, task: task))
        if preparations.count > Self.recentDragLimit { preparations.removeFirst().task.cancel() }
        return task
    }

    package func readyFolder(for sequence: Int) -> URL? {
        preparations.first { $0.sequence == sequence }?.folder
    }

    package func takeFolder(for sequence: Int) -> URL? {
        guard let folder = readyFolder(for: sequence) else { return nil }
        preparations.removeAll { $0.sequence == sequence }
        return folder
    }

    @concurrent private static func make(in root: URL) async -> (lease: FileHandle, folder: URL)? {
        guard let parent = try? ChosenFile.openDirectory(root.deletingLastPathComponent().path) else { return nil }
        defer { close(parent) }
        guard mkdirat(parent, root.lastPathComponent, 0o700) == 0 || errno == EEXIST,
              let lease = lock(root, mode: LOCK_SH) else { return nil }
        let name = UUID().uuidString
        guard mkdirat(lease.fileDescriptor, name, 0o700) == 0 else { return nil }
        return (lease, root.appending(path: name, directoryHint: .isDirectory))
    }

    private nonisolated static func lock(_ root: URL, mode: Int32) -> FileHandle? {
        guard let fd = try? ChosenFile.openDirectory(root.path) else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), flock(fd, mode | LOCK_NB) == 0 else { return nil }
        return handle
    }

    /// Take the exclusive lock before reading upload tickets. Another instance cannot start a
    /// new drop between the snapshot of the queue and removing a folder.
    package nonisolated func beginSweep() -> Sweep? {
        guard let lease = Self.lock(root, mode: LOCK_EX) else { return nil }
        return Sweep(root: root, lease: lease)
    }

    package nonisolated struct Sweep: Sendable {
        private static let lifetime: TimeInterval = 24 * 60 * 60
        fileprivate let root: URL
        fileprivate let lease: FileHandle

        package func removeExpired(keeping sources: [URL], now: Date = Date()) {
            defer { withExtendedLifetime(lease) {} }
            let prefix = root.lexicallyStandardized.path + "/"
            let kept = Set(sources.compactMap { source -> UUID? in
                let path = source.lexicallyStandardized.path
                guard path.hasPrefix(prefix), let name = path.dropFirst(prefix.count).split(separator: "/").first else { return nil }
                return UUID(uuidString: String(name))
            })
            let fd = lease.fileDescriptor
            guard let names = try? ChosenFile.names(in: fd) else { return }
            for name in names {
                guard let id = UUID(uuidString: name), id.uuidString == name, !kept.contains(id) else { continue }
                var info = stat()
                guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFDIR,
                      info.st_uid == geteuid() else { continue }
                let modified = TimeInterval(info.st_mtimespec.tv_sec) + TimeInterval(info.st_mtimespec.tv_nsec) / 1e9
                guard now.timeIntervalSince1970 - modified > Self.lifetime else { continue }
                let url = root.appending(path: name, directoryHint: .isDirectory)
                guard let chosen = try? ChosenFile(url, resolveParent: false), chosen.identity == FileIdentity.from(info) else { continue }
                try? chosen.remove()
            }
        }
    }
}
