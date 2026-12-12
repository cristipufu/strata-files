import AppKit
import Testing
@testable import Strata
@testable import StrataFiles
@testable import StrataModel

@MainActor struct NativeCollectionBoundsTests {
    @Test func aGalleryOpeningIntoBatchesKeepsItsNativeCountsAndChosenThumbnails() throws {
        let names = (0...256).map { String(format: "%03d.txt", $0) }
        let tree = try TestTree(names)
        let entries = try names.map { try #require(FileEntry(url: tree.url($0))) }
        let environment = try IndependentEnvironment()
        let services = environment.services
        let gallery = GalleryViewController(thumbnails: services.thumbnails, copies: services.copies,
            clipboard: services.clipboard, statuses: try .isolated(), makeStrip: GalleryUpdateProbe.init(copies:))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 440),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = gallery
        window.setContentSize(NSSize(width: 760, height: 440))
        defer {
            gallery.stopBackgroundWork()
            window.contentViewController = nil
            window.close()
            withExtendedLifetime(environment) {}
        }
        let strip = try #require(gallery.strip as? GalleryUpdateProbe)
        let first = Array(entries.dropFirst())
        gallery.setEntries(first, incremental: true)
        window.contentView?.superview?.layoutSubtreeIfNeeded()
        #expect(strip.numberOfItems(inSection: 0) == first.count)
        #expect(gallery.selectedEntries == [first[0]])
        let chosen = [first[0], first[2]]
        gallery.select(chosen.map(\.url), scroll: false)
        strip.collectionViewLayout?.invalidateLayout()
        gallery.setEntries(entries, incremental: true)
        gallery.view.layoutSubtreeIfNeeded()
        strip.layoutSubtreeIfNeeded()
        #expect(strip.updates == [.init(before: 256, added: 1, after: 257)])
        try #require(strip.numberOfItems(inSection: 0) == entries.count)
        #expect(gallery.selectedEntries == chosen)
        for index in [1, 3] {
            let item = try #require(strip.item(at: IndexPath(item: index, section: 0)) as? GalleryThumbnailItem)
            #expect(item.entry == entries[index])
        }
        #expect(tree.snapshot() == names)
    }

    @Test func earlierFilesArrivingBeforeTheFirstLayoutKeepVisibleIconsAndSelectionInSync() throws {
        let tree = try TestTree("a", "b", "c", "d")
        let entries = try ["a", "b", "c", "d"].map { try #require(FileEntry(url: tree.url($0))) }
        let environment = try IndependentEnvironment()
        let services = environment.services
        let probe = GridLayoutProbe()
        let grid = GridViewController(preferences: services.preferences, thumbnails: services.thumbnails,
            itemInfo: services.itemInfo, copies: services.copies, clipboard: services.clipboard,
            statuses: try .isolated(), layout: probe)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 950, height: 600),
                              styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = grid
        window.setContentSize(NSSize(width: 950, height: 600))
        defer { window.contentViewController = nil; window.close(); withExtendedLifetime(environment) {} }
        let collection = grid.collectionView
        let first = [entries[1], entries[3]]
        grid.setEntries(first)
        grid.select(first.map(\.url), scroll: false)
        probe.invalidateLayout()
        grid.setEntries(entries, incremental: true)
        grid.view.layoutSubtreeIfNeeded()
        collection.layoutSubtreeIfNeeded()
        #expect(probe.nativeCounts.contains(first.count))
        #expect(probe.nativeCounts.contains(entries.count))
        #expect(probe.invalidItems.isEmpty)
        try #require(collection.numberOfItems(inSection: 0) == entries.count)
        let visible = try entries.indices.map { index in
            let path = IndexPath(item: index, section: 0)
            let item = try #require(collection.item(at: path) as? GridItem)
            return item.entry?.url
        }
        #expect(visible == entries.map(\.url))
        #expect(grid.selectedEntries == first)
        #expect(tree.snapshot() == ["a", "b", "c", "d"])
    }

    @Test func iconsValidateIndexesBeforeRequestingNativeItems() throws {
        let environment = try IndependentEnvironment()
        let services = environment.services
        let controller = GridViewController(preferences: services.preferences, thumbnails: services.thumbnails,
            itemInfo: services.itemInfo, copies: services.copies, clipboard: services.clipboard, statuses: try .isolated())
        try checkIndexes(of: controller, replace: { controller.setEntries($0) })
    }

    @Test func galleryValidatesIndexesBeforeRequestingNativeItems() throws {
        let environment = try IndependentEnvironment()
        let services = environment.services
        let controller = GalleryViewController(thumbnails: services.thumbnails, copies: services.copies,
            clipboard: services.clipboard, statuses: try .isolated())
        defer { controller.stopBackgroundWork() }
        try checkIndexes(of: controller, replace: { controller.setEntries($0) })
    }

    private func checkIndexes(of source: any NSCollectionViewDataSource, replace: ([FileEntry]) -> Void) throws {
        let tree = try TestTree("one.txt", "two.txt")
        let entries = try ["one.txt", "two.txt"].map { try #require(FileEntry(url: tree.url($0))) }
        let collection = ItemCreationProbe()
        replace(entries)
        let valid = IndexPath(item: 1, section: 0)
        _ = source.collectionView(collection, itemForRepresentedObjectAt: valid)
        #expect(collection.requests == [valid])
        collection.requests = []

        let invalid = [IndexPath(), IndexPath(index: 0), IndexPath(indexes: [0, 0, 0]),
                       IndexPath(item: 0, section: 1), IndexPath(item: 2, section: 0),
                       IndexPath(item: Int.max, section: 0)]
        for path in invalid { _ = source.collectionView(collection, itemForRepresentedObjectAt: path) }
        #expect(collection.requests.isEmpty)
        #expect(source.collectionView(collection, numberOfItemsInSection: 0) == 2)
        #expect(source.collectionView(collection, numberOfItemsInSection: 1) == 0)
        #expect(source.collectionView(collection, numberOfItemsInSection: -1) == 0)

        replace([entries[0]])
        _ = source.collectionView(collection, itemForRepresentedObjectAt: valid)
        replace([])
        _ = source.collectionView(collection, itemForRepresentedObjectAt: IndexPath(item: 0, section: 0))
        #expect(collection.requests.isEmpty)
        #expect(source.collectionView(collection, numberOfItemsInSection: 0) == 0)
        #expect(tree.snapshot() == ["one.txt", "two.txt"])
    }
}

/// AppKit may ask for the old count for the first time when an insertion starts. Read it at that boundary
/// and intercept invalid updates before AppKit can throw inside the directory-loading task.
@MainActor private final class GalleryUpdateProbe: GalleryStripView {
    struct Update: Equatable {
        let before, added, after: Int
    }

    private(set) var updates: [Update] = []
    private var batchCount: Int?
    private var publishedCount: Int { dataSource?.collectionView(self, numberOfItemsInSection: 0) ?? 0 }

    override func performBatchUpdates(_ updates: (() -> Void)?, completionHandler: ((Bool) -> Void)?) {
        let previous = batchCount
        batchCount = publishedCount
        defer { batchCount = previous }
        super.performBatchUpdates(updates, completionHandler: completionHandler)
    }

    override func insertItems(at indexPaths: Set<IndexPath>) {
        let update = Update(before: batchCount ?? publishedCount, added: indexPaths.count, after: publishedCount)
        updates.append(update)
        guard update.before + update.added == update.after else { return reloadData() }
        super.insertItems(at: indexPaths)
    }
}

/// Intercept the real grid's attributes before AppKit receives them during each phase of an insertion.
@MainActor private final class GridLayoutProbe: GridLayout {
    private(set) var invalidItems: [IndexPath] = []
    private(set) var nativeCounts: [Int] = []

    override func layoutAttributesForElements(in rect: NSRect) -> [NSCollectionViewLayoutAttributes] {
        guard let collectionView, collectionView.numberOfSections == 1 else { return [] }
        let count = collectionView.numberOfItems(inSection: 0)
        nativeCounts.append(count)
        return super.layoutAttributesForElements(in: rect).filter { attributes in
            guard let path = attributes.indexPath, path.item >= count else { return true }
            invalidItems.append(path)
            return false
        }
    }
}

/// Observes native creation requests without passing invalid paths into AppKit.
@MainActor private final class ItemCreationProbe: NSCollectionView {
    var requests: [IndexPath] = []

    override func makeItem(withIdentifier identifier: NSUserInterfaceItemIdentifier, for indexPath: IndexPath) -> NSCollectionViewItem {
        requests.append(indexPath)
        return NSCollectionViewItem()
    }
}
