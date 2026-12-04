import Foundation

/// A sidebar owns interest in exactly the disk rows it displays. Scrolling and repeated layout passes only
/// change subscriptions when a row enters or leaves the viewport.
@MainActor final class SidebarDiskSpace {
    private let cache: VolumeCapacityCache
    private let updated: (URL) -> Void
    private var rows: [URL: VolumeCapacityCache.Disk.Observation] = [:]

    init(cache: VolumeCapacityCache, updated: @escaping (URL) -> Void) {
        self.cache = cache
        self.updated = updated
    }

    func display(_ visible: Set<URL>, refresh: Bool = false) {
        for url in rows.keys where !visible.contains(url) { rows.removeValue(forKey: url) }
        for url in visible {
            let disk = cache.disk(for: url, mountOnly: true)
            if rows[url]?.disk === disk {
                if refresh { disk?.refresh() }
            } else {
                rows[url] = disk?.observe { [weak self] in self?.updated(url) }
                disk?.refresh()
                updated(url)
            }
        }
    }

    func value(for url: URL) -> VolumeSpace? { rows[url]?.disk.value }
}
