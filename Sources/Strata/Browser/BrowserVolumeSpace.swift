import Foundation
import StrataModel
import StrataSupport

nonisolated struct VolumeSpace: Sendable, Equatable {
    static let resourceKeys: Set<URLResourceKey> = [.volumeAvailableCapacityKey, .volumeTotalCapacityKey, .volumeUUIDStringKey]

    let free: Int64
    let total: Int64?
    let volumeID: String?

    init(free: Int64, total: Int64? = nil, volumeID: String? = nil) {
        self.free = max(0, free)
        self.total = total
        self.volumeID = volumeID
    }

    struct Usage: Sendable {
        let used: Int64
        let total: Int64

        var fraction: Double { Double(used) / Double(total) }

        @MainActor var summary: String {
            String(localized: "\(Format.bytes(used)) used of \(Format.bytes(total))", comment: "Drive storage: actual occupied space and capacity")
        }
    }

    var usage: Usage? {
        guard let total, total > 0, free <= total else { return nil }
        return Usage(used: total - free, total: total)
    }
}

nonisolated struct VolumeSpaceReader: Sendable {
    let capacity: @Sendable (URL) async -> VolumeSpace?
    let includingReclaimable: @Sendable (URL) async -> Int64?
    let isInICloud: @Sendable (URL) async -> Bool
    let iCloudFree: @Sendable () async -> Int64?

    init(capacity: @escaping @Sendable (URL) async -> VolumeSpace? = Self.readCapacity,
         includingReclaimable: @escaping @Sendable (URL) async -> Int64? = Self.readIncludingReclaimable,
         isInICloud: @escaping @Sendable (URL) async -> Bool = ICloudReader.contains,
         iCloudFree: @escaping @Sendable () async -> Int64? = ICloudReader.readFree) {
        self.capacity = capacity
        self.includingReclaimable = includingReclaimable
        self.isInICloud = isInICloud
        self.iCloudFree = iCloudFree
    }

    static func readCapacity(_ folder: URL) async -> VolumeSpace? {
        await OwnThread.runUnlessCancelled {
            let url = URL(fileURLWithPath: folder.path)
            guard let values = try? url.resourceValues(forKeys: VolumeSpace.resourceKeys),
                  let free = values.volumeAvailableCapacity else { return nil }
            return VolumeSpace(free: Int64(free), total: values.volumeTotalCapacity.map(Int64.init), volumeID: values.volumeUUIDString)
        } ?? nil
    }

    /// This key asks CacheDelete to survey system services. Only a request for the tooltip needs it.
    static func readIncludingReclaimable(_ folder: URL) async -> Int64? {
        await OwnThread.runUnlessCancelled {
            let url = URL(fileURLWithPath: folder.path)
            return try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
        } ?? nil
    }
}

/// The footer belongs to the pane's settled folder. Listing the same folder again doesn't replace its capacity reads.
@MainActor final class BrowserVolumeSpace {
    private static let estimateLifetime: TimeInterval = 60

    private struct Estimate {
        weak var disk: VolumeCapacityCache.Disk?
        let bytes: Int64?
        let readAt: Date
    }

    private let cache: VolumeCapacityCache
    private let now: @Sendable () -> Date
    private var folder: URL?
    private var observation: VolumeCapacityCache.Disk.Observation?
    private var estimates: [String: Estimate] = [:]
    private(set) var value: VolumeSpace?
    var capacityTask: Task<Void, Never>? { observation?.disk.task }
    private(set) var detailsTask: Task<Void, Never>?
    private var iCloudMembership: Bool?
    private(set) var iCloudFree: Int64?
    private(set) var iCloudTask: Task<Void, Never>?

    var isInICloud: Bool { iCloudMembership == true }

    init(cache: VolumeCapacityCache, now: @escaping @Sendable () -> Date = Date.init) {
        self.cache = cache
        self.now = now
    }

    isolated deinit { cancelReads() }

    func show(_ folder: URL?) {
        guard folder != self.folder else { return }
        cancelReads()
        self.folder = folder
        value = nil
        iCloudFree = nil
        // iCloud Drive is told by its path, so the disk's space never shows there first.
        iCloudMembership = folder.flatMap { CloudFolders.cloudRoot(for: $0)?.provider } == .iCloud ? true : nil
    }

    func cancelReads() {
        observation = nil
        detailsTask?.cancel()
        detailsTask = nil
        iCloudTask?.cancel()
        iCloudTask = nil
    }

    var needsMountUpdate: Bool {
        guard let folder else { return false }
        return observation?.disk !== cache.disk(for: folder)
    }

    func refresh(changed: @escaping () -> Void) {
        guard let folder else { return }
        let disk = cache.disk(for: folder)
        if observation?.disk !== disk {
            cancelReads()
            observation = disk?.observe { [weak self, weak disk] in
                guard let self, observation?.disk === disk else { return }
                apply(disk?.value, changed: changed)
            }
        }
        disk?.refresh()
        apply(disk?.value, changed: changed)
        refreshICloud(folder, changed: changed)
    }

    private func refreshICloud(_ folder: URL, changed: @escaping () -> Void) {
        guard iCloudTask == nil, iCloudMembership != false else { return }
        if isInICloud {
            applyICloud(cache.iCloud.free, changed: changed)
            if cache.iCloud.isFresh { return }
        }
        let cache = cache, known = iCloudMembership
        iCloudTask = Task { [weak self] in
            let isInside: Bool = if let known { known } else { await cache.reader.isInICloud(folder) }
            guard !Task.isCancelled else { return }
            self?.settleICloud(isInside, changed: changed)
            if isInside { await cache.iCloud.refresh() }
            guard !Task.isCancelled, let self else { return }
            iCloudTask = nil
            if isInside { applyICloud(cache.iCloud.free, changed: changed) }
        }
    }

    private func settleICloud(_ isInside: Bool, changed: () -> Void) {
        guard iCloudMembership != isInside else { return }
        iCloudMembership = isInside
        guard isInside else { return }
        iCloudFree = cache.iCloud.free
        changed()
    }

    private func applyICloud(_ free: Int64?, changed: () -> Void) {
        guard free != iCloudFree else { return }
        iCloudFree = free
        changed()
    }

    private func apply(_ capacity: VolumeSpace?, changed: () -> Void) {
        guard capacity != value else { return }
        value = capacity
        changed()
    }

    /// Volumes without a UUID can still reuse an estimate within the same folder.
    private var estimateKey: String? {
        guard let value, let folder else { return nil }
        return value.volumeID ?? folder.path
    }

    var availableIncludingReclaimable: Int64? {
        guard let key = estimateKey, let estimate = estimates[key], estimate.disk === observation?.disk,
              isFresh(estimate.readAt, for: Self.estimateLifetime) else { return nil }
        return estimate.bytes
    }

    func requestDetails(changed: @escaping () -> Void) {
        guard let folder, detailsTask == nil else { return }
        refresh(changed: changed)
        guard self.folder == folder, let disk = observation?.disk else { return }
        let read = cache.reader.includingReclaimable
        detailsTask = Task { [weak self] in
            await disk.waitForCurrentRead()
            guard !Task.isCancelled else { return }
            defer { if !Task.isCancelled { self?.detailsTask = nil } }
            guard let key = self?.uncachedEstimateKey() else { return }
            let bytes = await read(folder)
            guard let self, !Task.isCancelled, estimateKey == key else { return }
            estimates[key] = Estimate(disk: disk, bytes: bytes, readAt: now())
            changed()
        }
    }

    private func uncachedEstimateKey() -> String? {
        estimates = estimates.filter { isFresh($0.value.readAt, for: Self.estimateLifetime) }
        guard let key = estimateKey, estimates[key]?.disk !== observation?.disk else { return nil }
        return key
    }

    private func isFresh(_ date: Date, for interval: TimeInterval) -> Bool {
        (0..<interval).contains(now().timeIntervalSince(date))
    }
}
