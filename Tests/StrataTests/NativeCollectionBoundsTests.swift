import AppKit
import Testing
@testable import Strata
@testable import StrataFiles
@testable import StrataModel

@MainActor struct NativeCollectionBoundsTests {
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
