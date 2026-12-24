import AppKit

extension Notification.Name {
    static let shelfChanged = Self("StrataShelfChanged")
}

/// The files gathered from anywhere. The floating window and every window's sidebar show the same ones.
final class Shelf {
    private(set) var items: [URL] = []
    /// Each item's icon, and theirs together, as last read.
    private(set) var icons: [URL: NSImage] = [:]
    private(set) var together: NSImage?
    /// Reading which items are still there, and their icons.
    private(set) var checking: Task<Void, Never>?

    /// Each item once, also when one batch names it twice.
    func add(_ urls: [URL]) {
        var known = Set(items.map(\.path))
        items += urls.filter { known.insert($0.path).inserted }
        refresh()
    }

    /// Items that were moved somewhere else leave the Shelf.
    func remove(_ moved: Set<URL>) {
        items.removeAll { moved.contains($0.lexicallyStandardized) }
        refresh()
    }

    func clear() {
        items.removeAll()
        refresh()
    }

    /// Shows the items, then reads which are still there and what they look like now, and shows that.
    func refresh() {
        changed()
        checking?.cancel()
        checking = nil
        let urls = items
        guard !urls.isEmpty else { return }
        checking = Task { [weak self] in
            // A newer refresh cancels this one: what it was waiting for is dropped, not waited behind.
            guard let there = await Self.there(urls),
                  let read = await IconCache.shared.currentIcons(forPaths: there.map(\.path)) else { return }
            let icons = Dictionary(there.compactMap { url in read[url.path].map { (url, $0) } }) { first, _ in first }
            let together = there.count > 1 ? await IconCache.shared.togetherIcon(forPaths: there.map(\.path)) : nil
            guard let self, !Task.isCancelled else { return }
            checking = nil
            let gone = Set(urls).subtracting(there)
            items.removeAll(where: gone.contains)
            self.icons = icons
            self.together = together
            changed()
        }
    }

    nonisolated private static func there(_ urls: [URL]) async -> [URL]? {
        await OwnThread.runUnlessCancelled {
            urls.filter { FileManager.default.fileExists(atPath: $0.path) }
        }
    }

    private func changed() { NotificationCenter.default.post(name: .shelfChanged, object: self) }
}
