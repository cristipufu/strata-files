import AppKit
import Testing
@testable import Strata
@testable import StrataModel

/// A Control-click opens the menu a right click does, on the item under it.
@MainActor struct ControlClickTests {
    /// Offers no menu, so none opens.
    private final class MenuRequests: FileCollectionViewDelegate {
        var backgrounds: [Bool] = []
        var selectionChanged: (() -> Void)?
        func fileView(_ view: NSViewController, open entries: [FileEntry]) { Issue.record("Opened") }
        func fileView(_ view: NSViewController, selectionDidChange urls: [URL]) { selectionChanged?() }
        func contextMenu(for view: NSViewController, background: Bool) -> NSMenu? {
            backgrounds.append(background)
            return nil
        }
        func fileView(_ view: NSViewController, drop urls: [URL], onto folder: URL?, info: NSDraggingInfo) -> Bool { false }
    }

    /// What AppKit does with a click: the view hit is asked for a menu, and gets the click if it has none.
    private func click(_ view: NSView, _ modifiers: NSEvent.ModifierFlags, type: NSEvent.EventType = .leftMouseDown) throws {
        let window = try #require(view.window), root = try #require(window.contentView?.superview)
        let point = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
        let event = try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: modifiers, timestamp: 0,
                                                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        let hit = try #require(root.hitTest(point))
        #expect(hit.isDescendant(of: view) && hit.menu(for: event) == nil)
        if type == .rightMouseDown { hit.rightMouseDown(with: event) }
        else { hit.mouseDown(with: event) }
    }

    @Test(arguments: [BrowserViewMode.grid, .gallery])
    func aControlClickOnAnItemAsksForItsMenu(_ mode: BrowserViewMode) async throws {
        _ = NSApplication.shared
        let tree = try TestTree("a folder/x.txt", "b.txt", "c.txt")
        let before = tree.snapshot(), environment = try IndependentEnvironment()
        let window = BrowserWindowController(location: tree.root, secondPane: nil, services: environment.services)
        window.split.splitView.autosaveName = nil
        window.window?.setFrameAutosaveName("")
        defer {
            window.allPanes.forEach { $0.stopBackgroundWork() }
            window.window?.contentViewController = nil
            window.close()
        }
        let browser = window.browser, requests = MenuRequests()
        await browser.directoryReads.task?.value
        browser.setMode(mode, remember: false)
        window.window?.layoutIfNeeded()
        let collection: FileCollectionView
        if mode == .grid {
            let grid = try #require(browser.presentations.gridController)
            grid.fileDelegate = requests
            collection = grid.collectionView
        } else {
            let gallery = try #require(browser.presentations.galleryController)
            gallery.fileDelegate = requests
            collection = gallery.strip
        }
        collection.layoutSubtreeIfNeeded()
        for index in [0, 1] {
            requests.backgrounds = []
            let path = IndexPath(item: index, section: 0)
            try click(try #require(collection.item(at: path)).view, .control)
            #expect(requests.backgrounds == [false] && collection.selectionIndexPaths == [path])
        }
        if let gallery = browser.presentations.galleryController {
            requests.backgrounds = []
            try click(gallery.view, .control)
            #expect(requests.backgrounds == [false] && collection.selectionIndexPaths == [IndexPath(item: 1, section: 0)])
        }
        let first = IndexPath(item: 0, section: 0), second = IndexPath(item: 1, section: 0)
        collection.selectionIndexPaths = [first, second]
        requests.backgrounds = []
        try click(try #require(collection.item(at: first)).view, .control)
        #expect(requests.backgrounds == [false] && collection.selectionIndexPaths == [first, second])

        requests.backgrounds = []
        requests.selectionChanged = { [weak collection] in collection?.selectionIndexPaths = [second] }
        try click(try #require(collection.item(at: first)).view, .control)
        #expect(collection.selectionIndexPaths == [second])
        #expect(requests.backgrounds.isEmpty)
        requests.backgrounds = []
        requests.selectionChanged = nil
        let reused = try #require(collection.item(at: first))
        reused.prepareForReuse()
        try click(reused.view, .control)
        try click(reused.view, [], type: .rightMouseDown)
        #expect(requests.backgrounds.isEmpty && collection.selectionIndexPaths == [second])
        #expect(tree.snapshot() == before)
    }

    @Test func aControlClickInASpacePreviewAsksForTheItemsMenu() throws {
        let tree = try TestTree("a.txt", "b.txt")
        let environment = try IndependentEnvironment(), services = environment.services
        let grid = PreviewGridController(preferences: services.preferences, thumbnails: services.thumbnails)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 400), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = grid.view
        defer {
            grid.close()
            window.contentView = nil
            window.close()
        }
        let items = try ["a.txt", "b.txt"].map { PreviewItem(.file(try #require(FileEntry(url: tree.url($0))))) }
        grid.apply(items, selected: items[0])
        window.layoutIfNeeded()
        grid.collection.layoutSubtreeIfNeeded()
        var asked = 0
        grid.onContextMenu = {
            asked += 1
            return nil
        }
        let second = IndexPath(item: 1, section: 0)
        try click(try #require(grid.collection.item(at: second)).view, .control)
        #expect(asked == 1 && grid.collection.selectionIndexPaths == [second])
        let first = IndexPath(item: 0, section: 0)
        let reused = try #require(grid.collection.item(at: first))
        reused.prepareForReuse()
        try click(reused.view, .control)
        #expect(asked == 1 && grid.collection.selectionIndexPaths == [second])
        grid.pause()
        try click(try #require(grid.collection.item(at: second)).view, .control)
        #expect(asked == 1 && grid.collection.selectionIndexPaths == [second])
        grid.apply(items, selected: items[0])
        grid.collection.layoutSubtreeIfNeeded()
        grid.onSelection = { [weak grid] _ in grid?.apply(Array(items.reversed()), selected: items[0]) }
        try click(try #require(grid.collection.item(at: second)).view, .control)
        #expect(grid.selectedIndex == 1 && asked == 1)
        grid.apply(.files(items.compactMap(\.entry)), selection: 0)
        grid.collection.layoutSubtreeIfNeeded()
        grid.onSelection = nil
        try click(try #require(grid.collection.item(at: second)).view, .control)
        #expect(grid.selectedIndex == 1 && asked == 2)

        grid.onSelection = { [weak grid] _ in grid?.close() }
        try click(try #require(grid.collection.item(at: second)).view, .control)
        #expect(grid.items.isEmpty && asked == 2)
        #expect(tree.snapshot() == ["a.txt", "b.txt"])
    }
}
