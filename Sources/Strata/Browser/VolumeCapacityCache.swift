import AppKit
import StrataSupport

/// Shared by the visible rows and footers in one browser environment. The kernel's mount table can be read
/// without contacting a disk. Only demand for a particular mounted volume starts a capacity query.
@MainActor final class VolumeCapacityCache {
    static let mountsChanged = Notification.Name("StrataCapacityMountsChanged")
    typealias Delay = @Sendable (Duration) async -> Void
    let reader: VolumeSpaceReader
    let iCloud: ICloudStorage
    private let workspace: NotificationCenter
    private let delay: Delay
    private let readMounts: () -> [MountPoints.Volume]
    private let now: @Sendable () -> Date
    private var mounts: [String: MountPoints.Volume] = [:]
    private var disks: [MountPoints.Volume: Disk] = [:]

    init(reader: VolumeSpaceReader, workspace: NotificationCenter, now: @escaping @Sendable () -> Date = Date.init,
         delay: @escaping Delay = { try? await Task.sleep(for: $0) },
         mounts: @escaping () -> [MountPoints.Volume] = MountPoints.volumes) {
        self.reader = reader
        iCloud = ICloudStorage(read: reader.iCloudFree, now: now)
        self.workspace = workspace
        self.now = now
        self.delay = delay
        readMounts = mounts
        reloadMounts()
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification, NSWorkspace.didRenameVolumeNotification] {
            workspace.addObserver(self, selector: #selector(mountTableChanged(_:)), name: name, object: nil)
        }
    }

    isolated deinit { workspace.removeObserver(self) }

    @objc private func mountTableChanged(_ notice: Notification) {
        let path = (notice.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL).map { PathSpelling.system(PathSpelling.short($0)) }
        reloadMounts(replaced: path, removed: notice.name == NSWorkspace.didUnmountNotification)
    }

    private func reloadMounts(replaced path: String? = nil, removed: Bool = false) {
        var current: [String: MountPoints.Volume] = [:]
        for mount in readMounts() { current[mount.path] = mount }
        if removed, let path { current.removeValue(forKey: path) }
        guard current != mounts || path != nil else { return }
        mounts = current
        let retired = disks.keys.filter { current[$0.path] != $0 || $0.path == path }
        for volume in retired { disks.removeValue(forKey: volume)?.retire() }
        NotificationCenter.default.post(name: Self.mountsChanged, object: self)
    }

    private func volume(containing path: String) -> MountPoints.Volume? {
        let isUnderVolumes = path.hasPrefix("/Volumes/")
        var path = PathSpelling.system(path)
        while path != "/" {
            if let volume = mounts[path] { return volume }
            // A disappeared share must never display the startup disk's free space.
            if isUnderVolumes, path == "/Volumes" { return nil }
            guard let slash = path.lastIndex(of: "/") else { return nil }
            path = slash == path.startIndex ? "/" : String(path[..<slash])
        }
        return mounts["/"]
    }

    func disk(for folder: URL, mountOnly: Bool = false) -> Disk? {
        let path = PathSpelling.short(folder)
        guard let volume = mountOnly ? mounts[PathSpelling.system(path)] : volume(containing: path) else { return nil }
        if let disk = disks[volume] { return disk }
        let disk = Disk(root: URL(filePath: volume.path, directoryHint: .isDirectory), read: reader.capacity, now: now, delay: delay)
        disks[volume] = disk
        return disk
    }

    enum Change { case hint, completedOperation }

    /// Broad changes reach visible local disks. Known paths can also refresh their specific network share.
    func refreshObserved(changedPaths: Set<String>?, after change: Change = .hint) {
        let eligible = disks.filter { _, disk in change == .hint ? disk.needsRead : disk.isObserved }
        guard !eligible.isEmpty else { return }
        let affected = changedPaths.map { Set($0.compactMap(volume(containing:))) }
        for (volume, disk) in eligible where affected?.contains(volume) ?? volume.isLocal {
            switch change {
            case .hint: disk.refresh()
            case .completedOperation: disk.filesChanged()
            }
        }
    }

    @MainActor final class Disk {
        static let freshness: TimeInterval = 60
        let root: URL
        private let read: @Sendable (URL) async -> VolumeSpace?
        private let now: @Sendable () -> Date
        private let delay: Delay
        private(set) var deferredRefresh: Task<Void, Never>?
        private var changedDuringRead = false
        private var sampledAt: Date?
        private(set) var value: VolumeSpace?
        private(set) var task: Task<Void, Never>?
        private var retired = false
        private var waitingForSample: [UUID: AsyncStream<Void>.Continuation] = [:]
        private var observers: [UUID: () -> Void] = [:]
        var isObserved: Bool { !observers.isEmpty }
        fileprivate var needsRead: Bool {
            guard isObserved, !retired, task == nil else { return false }
            return remainingFreshness == 0
        }

        private var remainingFreshness: TimeInterval {
            guard let age = sampledAt.map({ now().timeIntervalSince($0) }), age >= 0 else { return 0 }
            return max(0, Self.freshness - age)
        }

        init(root: URL, read: @escaping @Sendable (URL) async -> VolumeSpace?, now: @escaping @Sendable () -> Date, delay: @escaping Delay) {
            self.root = root
            self.read = read
            self.now = now
            self.delay = delay
        }

        isolated deinit {
            task?.cancel()
            deferredRefresh?.cancel()
        }

        func observe(_ changed: @escaping () -> Void) -> Observation {
            let id = UUID()
            observers[id] = changed
            return Observation(disk: self, id: id)
        }

        /// A copy can finish a second after a sample. Schedule one follow-up when that sample expires,
        /// even if the user then leaves the window untouched. Another operation shares the same follow-up.
        fileprivate func filesChanged() {
            guard isObserved, !retired else { return }
            if task != nil {
                changedDuringRead = true
                return
            }
            guard deferredRefresh == nil else { return }
            let remaining = remainingFreshness
            guard remaining > 0 else { refresh(); return }
            deferredRefresh = Task { [weak self, delay] in
                await delay(.seconds(remaining))
                guard let self, !Task.isCancelled else { return }
                deferredRefresh = nil
                sampledAt = nil
                refresh()
            }
        }

        func refresh() {
            guard needsRead else { return }
            cancelDeferredRefresh()
            task = Task { [weak self, read, root] in
                guard !Task.isCancelled else { return }
                guard self?.isObserved == true else { self?.finishRead(); return }
                let result = await read(root)
                guard let self, !Task.isCancelled else { return }
                finishRead()
                sampledAt = now()
                let needsFollowUp = changedDuringRead
                changedDuringRead = false
                publish(result)
                if needsFollowUp { filesChanged() }
            }
        }

        fileprivate func retire() {
            retired = true
            cancelDeferredRefresh()
            task?.cancel()
            finishRead()
            publish(nil)
        }

        /// A tooltip can leave independently while a stalled share still has a physical read in flight.
        func waitForCurrentRead() async {
            guard task != nil, !Task.isCancelled else { return }
            let id = UUID()
            let (stream, continuation) = AsyncStream<Void>.makeStream()
            waitingForSample[id] = continuation
            defer { waitingForSample.removeValue(forKey: id) }
            var iterator = stream.makeAsyncIterator()
            _ = await iterator.next()
        }

        private func finishRead() {
            task = nil
            let waiters = waitingForSample
            waitingForSample.removeAll()
            for waiter in waiters.values { waiter.finish() }
        }

        private func cancelDeferredRefresh() {
            deferredRefresh?.cancel()
            deferredRefresh = nil
        }

        private func removeObserver(_ id: UUID) {
            observers.removeValue(forKey: id)
            if !isObserved {
                changedDuringRead = false
                cancelDeferredRefresh()
            }
        }

        private func publish(_ result: VolumeSpace?) {
            guard value != result else { return }
            value = result
            for update in observers.values { update() }
        }

        @MainActor final class Observation {
            let disk: Disk
            private let id: UUID
            fileprivate init(disk: Disk, id: UUID) {
                self.disk = disk
                self.id = id
            }
            isolated deinit { disk.removeObserver(id) }
        }
    }
}
