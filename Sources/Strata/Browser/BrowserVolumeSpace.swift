import Foundation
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
}

nonisolated struct VolumeSpaceReader: Sendable {
    let capacity: @Sendable (URL) async -> VolumeSpace?
    let includingReclaimable: @Sendable (URL) async -> Int64?
    /// What the home Trash holds; the sidebar shows it on the Trash row.
    let trashSize: @Sendable () async -> Int64?

    init(capacity: @escaping @Sendable (URL) async -> VolumeSpace? = Self.readCapacity,
         includingReclaimable: @escaping @Sendable (URL) async -> Int64? = Self.readIncludingReclaimable,
         trashSize: @escaping @Sendable () async -> Int64? = Trash.homeSize) {
        self.capacity = capacity
        self.includingReclaimable = includingReclaimable
        self.trashSize = trashSize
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
    static let refreshInterval: TimeInterval = 60
    private static let estimateLifetime: TimeInterval = 60

    private struct Estimate {
        let bytes: Int64?
        let readAt: Date
    }

    private let reader: VolumeSpaceReader
    private let now: @Sendable () -> Date
    private var folder: URL?
    private var capacityReadAt: Date?
    private var estimates: [String: Estimate] = [:]
    private(set) var value: VolumeSpace?
    private(set) var capacityTask: Task<Void, Never>?
    private(set) var detailsTask: Task<Void, Never>?

    init(reader: VolumeSpaceReader, now: @escaping @Sendable () -> Date = Date.init) {
        self.reader = reader
        self.now = now
    }

    isolated deinit { cancelReads() }

    func show(_ folder: URL?) {
        guard folder != self.folder else { return }
        cancelReads()
        self.folder = folder
        value = nil
        capacityReadAt = nil
    }

    func cancelReads() {
        capacityTask?.cancel()
        capacityTask = nil
        detailsTask?.cancel()
        detailsTask = nil
    }

    func refresh(changed: @escaping () -> Void) {
        guard let folder, capacityTask == nil else { return }
        if let capacityReadAt, isFresh(capacityReadAt, for: Self.refreshInterval) { return }
        let read = reader.capacity
        capacityTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let capacity = await read(folder)
            guard let self, !Task.isCancelled else { return }
            capacityTask = nil
            capacityReadAt = now()
            guard capacity != value else { return }
            value = capacity
            changed()
        }
    }

    /// Volumes without a UUID can still reuse an estimate within the same folder.
    private var estimateKey: String? {
        guard let value, let folder else { return nil }
        return value.volumeID ?? folder.path
    }

    var availableIncludingReclaimable: Int64? {
        guard let key = estimateKey, let estimate = estimates[key],
              isFresh(estimate.readAt, for: Self.estimateLifetime) else { return nil }
        return estimate.bytes
    }

    func requestDetails(changed: @escaping () -> Void) {
        guard let folder, detailsTask == nil else { return }
        refresh(changed: changed)
        let pendingCapacity = capacityTask, read = reader.includingReclaimable
        detailsTask = Task { [weak self] in
            await pendingCapacity?.value
            guard !Task.isCancelled else { return }
            defer { if !Task.isCancelled { self?.detailsTask = nil } }
            guard let key = self?.uncachedEstimateKey() else { return }
            let bytes = await read(folder)
            guard let self, !Task.isCancelled, estimateKey == key else { return }
            estimates[key] = Estimate(bytes: bytes, readAt: now())
            changed()
        }
    }

    private func uncachedEstimateKey() -> String? {
        estimates = estimates.filter { isFresh($0.value.readAt, for: Self.estimateLifetime) }
        guard let key = estimateKey, estimates[key] == nil else { return nil }
        return key
    }

    private func isFresh(_ date: Date, for interval: TimeInterval) -> Bool {
        (0..<interval).contains(now().timeIntervalSince(date))
    }
}
