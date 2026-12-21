import Foundation
import StrataSupport

/// A read-only sample. A path identifies a file, never the owner of the operation on that file.
struct CloudTransfer: Equatable, Identifiable {
    let id: UUID
    let url: URL
    let isUpload: Bool
    let mayIncludeChildren: Bool
    let amount: Amount?

    struct Amount: Equatable {
        let completed: Int64
        let total: Int64
        var fraction: Double { Double(completed) / Double(total) }

        init?(completed: Int64, total: Int64) {
            guard total > 0, (0...total).contains(completed) else { return nil }
            self.completed = completed
            self.total = total
        }
    }

    init?(id: UUID, progress: Progress, folder: URL) {
        let info = progress.userInfo
        guard progress.kind == .file, !progress.isCancelled, !progress.isFinished,
              let url = info[.fileURLKey] as? URL, Self.isLocal(url),
              url.fileViewKey == folder.fileViewKey || url.deletingLastPathComponent().fileViewKey == folder.fileViewKey
        else { return nil }
        let operation = info[.fileOperationKindKey]
        switch (operation as? Progress.FileOperationKind)?.rawValue ?? operation as? String {
        case Progress.FileOperationKind.downloading.rawValue: isUpload = false
        case Progress.FileOperationKind.uploading.rawValue: isUpload = true
        default: return nil
        }
        self.id = id
        self.url = url
        mayIncludeChildren = url.hasDirectoryPath || url.fileViewKey == folder.fileViewKey
            || (info[.fileTotalCountKey] != nil && info[.fileTotalCountKey] as? Int != 1)
        amount = Amount(completed: progress.completedUnitCount, total: progress.totalUnitCount)
    }

    static func isLocal(_ url: URL) -> Bool {
        guard url.isFileURL, (url.host ?? "").isEmpty || url.host == "localhost", url.path.hasPrefix("/"),
              !url.path.utf8.contains(0), url.query == nil, url.fragment == nil else { return false }
        return !url.path.split(separator: "/").contains { $0 == "." || $0 == ".." }
    }
}

/// One feed per open iCloud folder across the visible sidebars in this environment. Foundation delivers
/// progress for the folder itself and its direct children. This is intentionally a partial view of activity.
@MainActor final class CloudTransfers {
    static let changed = Notification.Name("StrataCloudTransfersChanged")
    static let folderLimit = 64

    struct Snapshot: Equatable {
        let files: [CloudTransfer]
        var isActive: Bool { !files.isEmpty }
        let isDownloading: Bool
        let isUploading: Bool
        let amount: CloudTransfer.Amount?

        init(files: [CloudTransfer]) {
            self.files = files
            isDownloading = files.contains { !$0.isUpload }
            isUploading = files.contains { $0.isUpload }
            amount = Self.combinedAmount(files)
        }

        /// A folder total can include a child transfer. Don't add overlapping or unknown amounts.
        private static func combinedAmount(_ files: [CloudTransfer]) -> CloudTransfer.Amount? {
            guard files.count > 1 else { return files.first?.amount }
            var completed: Int64 = 0, total: Int64 = 0
            var paths: Set<FilePathKey> = []
            for file in files {
                guard let amount = file.amount, !file.mayIncludeChildren,
                      paths.insert(file.url.fileViewKey).inserted,
                      total <= Int64.max - amount.total else { return nil }
                total += amount.total
                completed += amount.completed
            }
            return CloudTransfer.Amount(completed: completed, total: total)
        }
    }

    @MainActor final class Observation {
        private weak var owner: CloudTransfers?
        private let id = UUID()

        fileprivate init(_ owner: CloudTransfers) { self.owner = owner }
        isolated deinit { owner?.remove(id) }

        func display(_ folders: [URL]) { owner?.display(folders, for: id) }
    }

    let drive: URL
    private let subscribe: ProgressFeed.Subscribe
    private var scopes: [UUID: [URL]] = [:]
    private var feeds: [URL: ProgressFeed] = [:]
    private let schedule: LatestUpdate<Void>.Schedule
    private lazy var updates = LatestUpdate<Void>(schedule: schedule) { [weak self] _ in self?.publish() }
    private(set) var snapshot = Snapshot(files: [])

    init(drive: URL, subscribe: @escaping ProgressFeed.Subscribe,
         schedule: @escaping LatestUpdate<Void>.Schedule = LatestUpdate<Void>.onMain) {
        self.drive = CloudTransfer.isLocal(drive)
            ? URL(filePath: PathSpelling.short(drive), directoryHint: .isDirectory) : drive
        self.subscribe = subscribe
        self.schedule = schedule
    }

    isolated deinit { updates.cancel() }

    func observe() -> Observation { Observation(self) }

    private func display(_ folders: [URL], for id: UUID) {
        guard CloudTransfer.isLocal(drive) else { return }
        var scope = [drive]
        for folder in folders where CloudTransfer.isLocal(folder) && drive.fileViewKey.contains(folder.fileViewKey) {
            let url = URL(filePath: PathSpelling.short(folder), directoryHint: .isDirectory)
            if !scope.contains(url) { scope.append(url) }
            if scope.count == Self.folderLimit { break }
        }
        guard scopes[id] != scope else { return }
        scopes[id] = scope
        reconcile()
    }

    private func remove(_ id: UUID) {
        guard scopes.removeValue(forKey: id) != nil else { return }
        reconcile()
    }

    private func reconcile() {
        var wanted: Set<URL> = []
        // Give each sidebar's first visible folder priority over the deeper folders in another window.
        for index in 0..<(scopes.values.map(\.count).max() ?? 0) {
            for scope in scopes.values where scope.indices.contains(index) {
                wanted.insert(scope[index])
                if wanted.count == Self.folderLimit { break }
            }
            if wanted.count == Self.folderLimit { break }
        }
        for url in feeds.keys where !wanted.contains(url) { feeds.removeValue(forKey: url) }
        for url in wanted where feeds[url] == nil {
            feeds[url] = ProgressFeed(url, subscribe: subscribe, updates: updates)
        }
        if feeds.isEmpty { snapshot = Snapshot(files: []) }
        else { updates.send(()) }
    }

    private func publish() {
        var seen: Set<ObjectIdentifier> = []
        var files: [CloudTransfer] = []
        for (folder, feed) in feeds {
            feed.forEach { id, progress in
                guard let file = CloudTransfer(id: id, progress: progress, folder: folder),
                      seen.insert(ObjectIdentifier(progress)).inserted else { return }
                files.append(file)
            }
        }
        files.sort {
            let order = $0.url.path.localizedStandardCompare($1.url.path)
            return order == .orderedSame ? $0.id.uuidString < $1.id.uuidString : order == .orderedAscending
        }
        let next = Snapshot(files: files)
        guard next != snapshot else { return }
        snapshot = next
        NotificationCenter.default.post(name: Self.changed, object: self)
    }
}
