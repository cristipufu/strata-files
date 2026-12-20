import Foundation
import StrataArchives
import StrataModel

/// A file on its way to or from iCloud.
struct CloudTransfer: Equatable {
    let url: URL
    let isUpload: Bool
    let amount: CloudTransfers.Amount
    var canStop = false
}

/// What iCloud is downloading and uploading. macOS publishes the total for all of iCloud, which costs nothing to follow,
/// and each file's progress only to those who ask about its folder. Finding those folders is slow work for iCloud, so it
/// happens only while the files are listed and some are missing.
@MainActor final class CloudTransfers {
    static let changed = Notification.Name("StrataCloudTransfersChanged")
    typealias FindFolders = @Sendable (_ drive: URL) async -> [URL]
    typealias Delay = @Sendable (Duration) async -> Void
    private static let firstPause: Duration = .seconds(10), longestPause: Duration = .seconds(160)

    struct Amount: Equatable {
        let completed: Int64
        let total: Int64
        var fraction: Double { total > 0 ? min(max(Double(completed) / Double(total), 0), 1) : 0 }
    }

    let drive: URL
    private let subscribe: ProgressFeed.Subscribe
    private let findFolders: FindFolders
    private let foldersShown: () -> Set<String>
    private let delay: Delay
    private var overall: ProgressFeed?
    private var folders: [URL: ProgressFeed] = [:]
    private var listings = 0
    private var pause = CloudTransfers.firstPause
    private(set) var search: Task<Void, Never>?
    private(set) var isSearching = false

    init(drive: URL = CloudTransfers.home, subscribe: @escaping ProgressFeed.Subscribe = ProgressFeed.system,
         findFolders: @escaping FindFolders = CloudTransfers.foldersInUse, foldersShown: @escaping () -> Set<String> = { [] },
         delay: @escaping Delay = { try? await Task.sleep(for: $0) }) {
        self.drive = drive
        self.subscribe = subscribe
        self.findFolders = findFolders
        self.foldersShown = foldersShown
        self.delay = delay
    }

    isolated deinit { search?.cancel() }

    /// Nothing is followed before this, so a window's own environment never hears of the Mac's transfers.
    func start() {
        guard overall == nil else { return }
        overall = ProgressFeed(drive.deletingLastPathComponent(), subscribe: subscribe) { [weak self] in self?.update() }
    }

    /// One for each direction. Two parts of macOS can each publish the same uploads, slightly apart.
    private var total: [Progress] {
        Dictionary(grouping: overall?.progresses ?? [], by: Self.isUpload).values.compactMap { same in
            same.max { ($0.totalUnitCount, $0.completedUnitCount) < ($1.totalUnitCount, $1.completedUnitCount) }
        }
    }
    var isActive: Bool { !total.isEmpty }
    var isDownloading: Bool { total.contains { !Self.isUpload($0) } }
    var isUploading: Bool { total.contains(where: Self.isUpload) }

    var amount: Amount {
        Amount(completed: total.map(\.completedUnitCount).saturatingSum, total: total.map(\.totalUnitCount).saturatingSum)
    }

    var files: [CloudTransfer] {
        var found: [URL: CloudTransfer] = [:]
        for progress in folders.values.flatMap(\.progresses) {
            guard let url = progress.userInfo[.fileURLKey] as? URL else { continue }
            found[url] = CloudTransfer(url: url, isUpload: Self.isUpload(progress),
                                       amount: Amount(completed: progress.completedUnitCount, total: progress.totalUnitCount),
                                       canStop: Self.canStop(progress))
        }
        return found.values.sorted { $0.url.path.localizedStandardCompare($1.url.path) == .orderedAscending }
    }

    /// The file stays in iCloud, and opening or downloading it starts again.
    func stopDownload(of url: URL) {
        for progress in folders.values.flatMap(\.progresses) where progress.userInfo[.fileURLKey] as? URL == url && Self.canStop(progress) {
            progress.cancel()
        }
        update()
    }

    /// iCloud publishes uploads as not cancellable. Stopping one would also leave its only copy on this Mac.
    private static func canStop(_ progress: Progress) -> Bool {
        !isUpload(progress) && progress.isCancellable && !progress.isCancelled
    }

    /// Files still to finish that aren't in `files`: queued ones, or in a folder not found yet.
    var waiting: Int {
        let left = total.map { progress in
            let all = progress.userInfo[.fileTotalCountKey] as? Int ?? 0
            return max(0, all - (progress.userInfo[.fileCompletedCountKey] as? Int ?? 0))
        }
        return max(0, left.reduce(0, +) - files.count)
    }

    private static func isUpload(_ progress: Progress) -> Bool {
        progress.userInfo[.fileOperationKindKey] as? Progress.FileOperationKind == .uploading
            || progress.userInfo[.fileOperationKindKey] as? String == Progress.FileOperationKind.uploading.rawValue
    }

    func beginListing() {
        listings += 1
        guard listings == 1 else { return }
        pause = Self.firstPause
        follow(foldersShown().map { URL(filePath: $0, directoryHint: .isDirectory) }.filter { CloudFolders.contains($0, in: drive) })
        searchIfNeeded()
    }

    func endListing() {
        listings -= 1
        guard listings == 0 else { return }
        search?.cancel()
        search = nil
        isSearching = false
        folders.removeAll()
    }

    private func follow(_ urls: [URL]) {
        for url in urls where folders[url] == nil {
            folders[url] = ProgressFeed(url, subscribe: subscribe) { [weak self] in self?.update() }
        }
    }

    private func update() {
        searchIfNeeded()
        NotificationCenter.default.post(name: Self.changed, object: self)
    }

    private func searchIfNeeded() {
        guard listings > 0, search == nil, waiting > 0 else { return }
        isSearching = true
        let pause = pause
        self.pause = min(pause * 2, Self.longestPause)
        search = Task { [weak self, findFolders, delay, drive] in
            let found = await findFolders(drive)
            guard !Task.isCancelled else { return }
            self?.finishSearch(found)
            await delay(pause)
            guard !Task.isCancelled, let self else { return }
            search = nil
            searchIfNeeded()
        }
    }

    private func finishSearch(_ found: [URL]) {
        isSearching = false
        follow(found)
        NotificationCenter.default.post(name: Self.changed, object: self)
    }
}

extension CloudTransfers {
    static var home: URL {
        Places.home.appending(path: "Library/Mobile Documents/com~apple~CloudDocs", directoryHint: .isDirectory)
    }

    private nonisolated static let folderLimit = 200

    /// The folders iCloud Drive has unfinished files in, as its own tool lists them. Desktop and Documents are links there.
    @concurrent nonisolated static func foldersInUse(drive: URL) async -> [URL] {
        guard let result = try? await ProcessRunner.run("/usr/bin/brctl", ["status", "com.apple.CloudDocs"], timeout: 60,
                                                        options: .init(outputLimit: 4 << 20)) else { return [] }
        return folders(in: String(decoding: result.output, as: UTF8.self), drive: drive).map { $0.resolvingSymlinksInPath() }
    }

    nonisolated static func folders(in status: String, drive: URL) -> [URL] {
        var found: [URL] = []
        for line in status.split(whereSeparator: \.isNewline) {
            let text = line.replacing(/\u{1b}\[[0-9;]*m/, with: "").trimmingPrefix(while: \.isWhitespace)
            guard text.hasPrefix("Under /") else { continue }
            let names = text.dropFirst("Under /".count).split(separator: "/")
            guard !names.contains("."), !names.contains("..") else { continue }
            let folder = names.reduce(drive) { $0.appending(path: String($1), directoryHint: .isDirectory) }
            if !found.contains(folder) { found.append(folder) }
            if found.count == folderLimit { break }
        }
        return found
    }
}
