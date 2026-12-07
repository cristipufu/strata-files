import AppKit
import Testing
@testable import Strata
@testable import StrataFiles
@testable import StrataModel

/// With tabs in panes on, ⌘-double-click on a folder opens it in a new tab of the pane it was clicked in.
@MainActor struct CommandDoubleClickTests {
    private final class Fixture {
        let tree: TestTree
        let before: [String]
        let environment: IndependentEnvironment
        let controller: BrowserWindowController

        init(tabsInPanes: Bool = true) async throws {
            _ = NSApplication.shared
            tree = try TestTree("left/a/", "left/b/", "left/file.txt", "right/c/", "right/d/", "right/file.txt")
            before = tree.snapshot()
            environment = try IndependentEnvironment()
            environment.preferences.tabsInPanes = tabsInPanes
            controller = BrowserWindowController(location: tree.url("left"), secondPane: tree.url("right"), services: environment.services)
            controller.split.splitView.autosaveName = nil
            controller.window?.setFrameAutosaveName("")
            await settle()
        }

        func settle() async {
            for pane in controller.allPanes { await pane.browser.directoryReads.task?.value }
        }

        func close() {
            controller.allPanes.forEach { $0.stopBackgroundWork() }
            controller.window?.contentViewController = nil
            controller.close()
        }

        func tabCounts() -> [Int] { controller.sides.map(\.tabs.count) }
    }

    private func commandDoubleClick(at point: NSPoint, in window: NSWindow) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [.command], timestamp: 0,
                                        windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 2, pressure: 1))
    }

    @Test(arguments: [0, 1])
    func aCommandDoubleClickOnAListFolderOpensItInANewTabOfThatPane(_ index: Int) async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let controller = fixture.controller
        let clicked = controller.panes[index]
        // The other pane has focus, as clicking in a pane that isn't focused would find it.
        controller.focusTab(controller.panes[1 - index])
        let outline = clicked.browser.outlineView
        let row = try #require((0..<outline.numberOfRows).first { (outline.item(atRow: $0) as? FileNode)?.entry.isFolder == true })
        let rect = outline.rect(ofRow: row)
        let window = try #require(controller.window)

        outline.mouseDown(with: try commandDoubleClick(at: outline.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil), in: window))
        await fixture.settle()

        let folder = try #require((outline.item(atRow: row) as? FileNode)?.entry.url)
        var expected = [1, 1]
        expected[index] = 2
        #expect(fixture.tabCounts() == expected)
        #expect(controller.sides[index].tabs.first === clicked)
        #expect(controller.sides[index].pane.location.lexicallyStandardized.path == folder.lexicallyStandardized.path)
        #expect(clicked.location.lexicallyStandardized.path != folder.lexicallyStandardized.path)
        #expect(fixture.tree.snapshot() == fixture.before)
    }

    @Test func aCommandDoubleClickOnAListFileOrWithTheSettingOffOpensNoTab() async throws {
        for tabsInPanes in [true, false] {
            let fixture = try await Fixture(tabsInPanes: tabsInPanes)
            defer { fixture.close() }
            let outline = fixture.controller.browser.outlineView
            let handler = try #require(outline.onCommandDoubleClick)
            let rows = (0..<outline.numberOfRows).compactMap { row in (outline.item(atRow: row) as? FileNode).map { (row, $0.entry.isFolder) } }
            try #require(rows.contains { $0.1 } && rows.contains { !$0.1 })

            for (row, isFolder) in rows where !isFolder || !tabsInPanes { #expect(!handler(row)) }

            #expect(fixture.tabCounts() == [1, 1])
            #expect(fixture.tree.snapshot() == fixture.before)
        }
    }

    @Test(arguments: [BrowserViewMode.grid, .gallery])
    func aCommandDoubleClickOnAFolderInIconsAndGalleryOpensItInANewTab(_ mode: BrowserViewMode) async throws {
        let fixture = try await Fixture()
        defer { fixture.close() }
        let controller = fixture.controller
        let pane = controller.panes[0]
        pane.browser.setMode(mode, remember: false)
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        let folder: URL
        let opened: Bool
        switch mode {
        case .grid:
            let grid = try #require(pane.browser.presentations.gridController)
            let (point, entry) = try #require(Self.points(in: grid.collectionView).lazy.compactMap { point in
                grid.itemIndex(at: point).map { (point, grid.entries[$0]) }
            }.first { $0.1.isFolder })
            folder = entry.url
            opened = grid.openFolderInNewTab(at: point)
        default:
            let gallery = try #require(pane.browser.presentations.galleryController)
            let (point, entry) = try #require(Self.points(in: gallery.strip).lazy.compactMap { point in
                gallery.strip.indexPathForItem(at: point).map { (point, gallery.entries[$0.item]) }
            }.first { $0.1.isFolder })
            folder = entry.url
            opened = gallery.openFolderInNewTab(at: point)
        }
        await fixture.settle()

        #expect(opened)
        #expect(fixture.tabCounts() == [2, 1])
        #expect(controller.sides[0].pane.location.lexicallyStandardized.path == folder.lexicallyStandardized.path)
        #expect(fixture.tree.snapshot() == fixture.before)
    }

    @Test(arguments: [BrowserViewMode.grid, .gallery])
    func iconsAndGalleryOpenNoTabForAFileOrWithTheSettingOff(_ mode: BrowserViewMode) async throws {
        for tabsInPanes in [true, false] {
            let fixture = try await Fixture(tabsInPanes: tabsInPanes)
            defer { fixture.close() }
            let pane = fixture.controller.panes[0]
            pane.browser.setMode(mode, remember: false)
            fixture.controller.window?.contentView?.layoutSubtreeIfNeeded()
            let clicks: [(point: NSPoint, isFolder: Bool)]
            let open: (NSPoint) -> Bool
            switch mode {
            case .grid:
                let grid = try #require(pane.browser.presentations.gridController)
                clicks = Self.points(in: grid.collectionView).compactMap { point in grid.itemIndex(at: point).map { (point, grid.entries[$0].isFolder) } }
                open = grid.openFolderInNewTab(at:)
            default:
                let gallery = try #require(pane.browser.presentations.galleryController)
                clicks = Self.points(in: gallery.strip).compactMap { point in gallery.strip.indexPathForItem(at: point).map { (point, gallery.entries[$0.item].isFolder) } }
                open = gallery.openFolderInNewTab(at:)
            }
            try #require(clicks.contains { !$0.isFolder })

            for click in clicks where !click.isFolder || !tabsInPanes { #expect(!open(click.point)) }

            #expect(fixture.tabCounts() == [1, 1])
        }
    }

    /// Points across `view`, to find what is drawn there.
    private static func points(in view: NSView) -> [NSPoint] {
        stride(from: view.bounds.minY + 2, to: view.bounds.maxY, by: 6).flatMap { y in
            stride(from: view.bounds.minX + 2, to: view.bounds.maxX, by: 6).map { NSPoint(x: $0, y: y) }
        }
    }
}
