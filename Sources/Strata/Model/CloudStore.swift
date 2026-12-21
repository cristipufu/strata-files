import Foundation
import StrataSupport

extension Notification.Name {
    /// Cloud states were read (or changed) for items in a shown folder (object: the store); visible cells redraw their
    /// badges.
    package static let cloudStatusChanged = Notification.Name("StrataCloudStatusChanged")
}

/// The cloud states of the items in the folders being shown, read off the main thread and only for cloud folders (others
/// cost one check per folder). Folders a window shows are kept; while anything in them is moving, they're read again
/// every couple of seconds, so badges follow the transfer.
@MainActor package final class CloudStore {
    package static let shared = CloudStore()

    /// The folders the app's windows show, as the app tells it at launch: only those are polled and kept.
    package var foldersShown: () -> Set<String> = { [] }

    package typealias Reader = @concurrent @Sendable ([String], String) async -> (paths: [String], statuses: [String: CloudStatus])?
    private let reader: Reader
    private let allowance = WorkAllowance(limit: 2)
    private final class FolderRead {
        let id = UUID()
        var paths: [String] = []
        var known: Set<String> = []
        func append(_ additions: [String]) -> [String] {
            additions.filter { path in
                guard known.insert(path).inserted else { return false }
                paths.append(path)
                return true
            }
        }
    }
    private var generations: [String: FolderRead] = [:]
    private var requests: [UUID: (folder: String, task: Task<Void, Never>)] = [:]

    package init(reader: @escaping Reader = CloudStore.read) { self.reader = reader }
    isolated deinit { poll?.invalidate(); for request in requests.values { request.task.cancel() } }

    private var statuses: [String: CloudStatus] = [:]
    /// Cloud folders read, most recently loaded last.
    private var folders: [String] = []
    private var items: [String: FolderRead] = [:]
    private var contents: [String: Contents] = [:]
    private var poll: Timer?
    /// Folders to read again for a few rounds after Download Now or Remove Download (the change may take a moment to
    /// start), with the rounds left.
    private var forced: [String: Int] = [:]
    /// Past this many folders, the least recently loaded that no window shows are forgotten.
    private static let keptFolders = 48

    package func status(for url: URL) -> CloudStatus? {
        status(at: url.lexicallyStandardized.path)
    }

    /// The caller already has a normalized listing key. File views use this same evidence as the status badge.
    package func awaitsDownload(_ path: String) -> Bool { status(at: path)?.isPendingDownload == true }

    private func status(at path: String) -> CloudStatus? {
        let own = statuses[path]
        guard own == .folder, let contents = contents[path] else { return own }
        return contents.folderStatus
    }

    /// Only evidence from listings can add a badge to a folder. An empty or partial listing cannot prove it is offline.
    private struct Contents {
        var active = 0
        var downloading = 0
        var missing = 0

        var folderStatus: CloudStatus {
            if downloading > 0 { return .downloading }
            return missing > 0 ? .partlyDownloaded : .folder
        }

        mutating func record(_ status: CloudStatus?, delta: Int) {
            switch status {
            case .downloading: downloading += delta
            case .cloudOnly, .partlyDownloaded, .outdated: missing += delta
            default: break
            }
        }
    }

    package struct Changes: Sendable {
        package private(set) var paths = Set<String>()
        package private(set) var availability = Set<String>()

        package init?(_ notification: Notification) {
            guard let changes = notification.userInfo?["changes"] as? Self else { return nil }
            self = changes
        }

        fileprivate init() {}

        fileprivate mutating func record(_ path: String, from old: CloudStatus?, to new: CloudStatus?) {
            guard old != new else { return }
            paths.insert(path)
            if (old?.isPendingDownload == true) != (new?.isPendingDownload == true) { availability.insert(path) }
        }
    }

    private func notify(_ changes: Changes) {
        guard !changes.paths.isEmpty else { return }
        NotificationCenter.default.post(name: .cloudStatusChanged, object: self, userInfo: ["changes": changes])
    }

    /// Reads listed items by their captured, lexically normalized path keys, without renormalizing URLs on the UI thread.
    @discardableResult package func load(paths: [String], in folder: URL) -> Task<Void, Never>? {
        let key = folder.lexicallyStandardized.path
        let generation = FolderRead()
        generations[key] = generation
        let added = generation.append(paths)
        cancelReads(in: key)
        guard generations[key] === generation else { return nil }
        return enqueue(added, in: key, generation: generation.id)
    }

    @discardableResult package func append(paths: [String], in folder: URL) -> Task<Void, Never>? {
        let key = folder.lexicallyStandardized.path
        guard let generation = generations[key] else { return load(paths: paths, in: folder) }
        let added = generation.append(paths)
        return added.isEmpty ? nil : enqueue(added, in: key, generation: generation.id)
    }

    @discardableResult private func enqueue(_ paths: [String], in key: String, generation: UUID) -> Task<Void, Never> {
        let id = UUID(), reader = reader, allowance = allowance
        let task = Task { [weak self] in
            defer { self?.requests[id] = nil }
            guard !Task.isCancelled else { return }
            let result = await allowance.run { await reader(paths, key) }
            guard let self else { return }
            guard !Task.isCancelled, let current = generations[key], current.id == generation, let result else { return }
            var changes = Changes()
            if let result {
                remember(key, generation: current, checked: result.paths, result.statuses, changes: &changes)
                trim(changes: &changes)
            } else {
                forget(key, changes: &changes)
            }
            notify(changes)
            schedulePoll()
        }
        requests[id] = (key, task)
        return task
    }

    private func cancelReads(in key: String) {
        let old = requests.filter { $0.value.folder == key }
        for id in old.keys { requests[id] = nil }
        for request in old.values { request.task.cancel() }
    }

    /// Reads these folders again (after Download Now or Remove Download), and keeps reading them for a while.
    package func refresh(_ folders: Set<URL>) {
        for folder in folders {
            let key = folder.lexicallyStandardized.path
            guard items[key] != nil else { continue }
            forced[key] = 5
            readAgain(key)
        }
    }

    private func remember(_ key: String, generation: FolderRead, checked: [String], _ read: [String: CloudStatus],
                          changes: inout Changes) {
        let before = status(at: key)
        if let prior = items[key], prior !== generation {
            for path in prior.paths where !generation.known.contains(path) {
                update(path, in: key, to: nil, changes: &changes)
            }
        }
        for path in checked where generation.known.contains(path) {
            update(path, in: key, to: read[path], changes: &changes)
        }
        items[key] = generation
        updateAncestors(of: key, from: before, changes: &changes)
        folders.removeAll { $0 == key }
        folders.append(key)
    }

    private func update(_ path: String, in folder: String, to value: CloudStatus?, changes: inout Changes) {
        let old = statuses[path]
        guard old != value else { return }
        let before = status(at: path)
        statuses[path] = value
        let after = status(at: path)
        contents[folder, default: Contents()].active += (value?.isActive == true ? 1 : 0) - (old?.isActive == true ? 1 : 0)
        contents[folder]?.record(before, delta: -1)
        contents[folder]?.record(after, delta: 1)
        changes.record(path, from: before, to: after)
    }

    /// Derive the ancestors of a changed listing in memory. An outstanding parent read can only change its own facts.
    private func updateAncestors(of folder: String, from previous: CloudStatus?, changes: inout Changes) {
        var path = folder, before = previous
        while before != status(at: path) {
            let after = status(at: path)
            changes.record(path, from: before, to: after)
            let parent = (path as NSString).deletingLastPathComponent
            guard parent != path, items[parent]?.known.contains(path) == true else { return }
            let prior = status(at: parent)
            contents[parent]?.record(before, delta: -1)
            contents[parent]?.record(after, delta: 1)
            path = parent
            before = prior
        }
    }

    private func trim(changes: inout Changes) {
        guard folders.count > Self.keptFolders else { return }
        let shown = foldersShown()
        for key in folders where folders.count > Self.keptFolders && !shown.contains(key) {
            forget(key, changes: &changes)
        }
    }

    private func forget(_ key: String, changes: inout Changes) {
        generations[key] = nil
        cancelReads(in: key)
        let before = status(at: key)
        for path in items.removeValue(forKey: key)?.paths ?? [] {
            changes.record(path, from: status(at: path), to: nil)
            statuses[path] = nil
        }
        contents[key] = nil
        updateAncestors(of: key, from: before, changes: &changes)
        folders.removeAll { $0 == key }
        forced[key] = nil
    }

    /// Polls while a transfer is under way in a shown folder, or one was just asked for.
    private func schedulePoll() {
        guard poll == nil, !foldersToPoll().isEmpty else { return }
        poll = Timer.scheduledTimer(withTimeInterval: 2, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.pollFired() }
        }
    }

    private func foldersToPoll() -> [String] {
        let shown = foldersShown()
        return folders.filter { key in
            forced[key] != nil || shown.contains(key) && (contents[key]?.active ?? 0) > 0
        }
    }

    private func pollFired() {
        poll = nil
        for key in foldersToPoll() {
            if let rounds = forced[key] { forced[key] = rounds > 1 ? rounds - 1 : nil }
            readAgain(key)
        }
    }

    private func readAgain(_ key: String) {
        guard let generation = generations[key], !requests.values.contains(where: { $0.folder == key }) else { return }
        enqueue(generation.paths, in: key, generation: generation.id)
    }

    /// The listed paths and their states, or nil when `folder` isn't a cloud folder (checked first: ordinary
    /// folders cost nothing more).
    @concurrent
    package static func read(_ paths: [String], in folder: String) async -> (paths: [String], statuses: [String: CloudStatus])? {
        guard CloudStatus.isCloudFolder(URL(fileURLWithPath: folder)) else { return nil }
        var result: [String: CloudStatus] = [:]
        for path in paths {
            if Task.isCancelled { return nil }
            if let status = CloudStatus.read(URL(fileURLWithPath: path)) { result[path] = status }
        }
        return (paths, result)
    }
}
