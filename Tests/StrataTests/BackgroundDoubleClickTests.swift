import AppKit
import Testing
@testable import Strata
@testable import StrataFiles
@testable import StrataModel

struct BackgroundDoubleClickTests {
    let testEnvironment: IndependentEnvironment

    init() throws { testEnvironment = try IndependentEnvironment() }

    @Test func theSettingIsOffUntilChosenAndKept() throws {
        let preferences = try Prefs.isolated()
        #expect(!preferences.doubleClickBackgroundOpensParent)
        preferences.doubleClickBackgroundOpensParent = true
        let reopened = Prefs(defaults: try #require(UserDefaults(suiteName: preferences.domainName)), domainName: preferences.domainName)
        #expect(reopened.doubleClickBackgroundOpensParent)
    }

    @Test(arguments: [BrowserViewMode.list, .grid, .gallery])
    func aBackgroundDoubleClickOpensTheEnclosingFolderInItsOwnPane(mode: BrowserViewMode) async throws {
        for paneIndex in 0...1 {
            let fixture = try await Fixture(environment: testEnvironment, mode: mode, goesUp: true)
            defer { fixture.close() }
            let pane = fixture.controller.panes[paneIndex]
            let other = fixture.controller.panes[1 - paneIndex]
            let otherLocation = other.location
            let origin = pane.location
            fixture.controller.activate(other)

            try fixture.doubleClickBackground(of: pane)
            await pane.browser.directoryReads.task?.value

            #expect(pane.location.standardizedFileURL.fileViewKey == origin.deletingLastPathComponent().standardizedFileURL.fileViewKey)
            #expect(pane.browser.selectedURLs.map { $0.standardizedFileURL.fileViewKey } == [origin.standardizedFileURL.fileViewKey])
            #expect(fixture.controller.browser === pane.browser)
            #expect(other.location == otherLocation)
            #expect(fixture.tree.snapshot() == fixture.before)
        }
    }

    @Test(arguments: [BrowserViewMode.list, .grid, .gallery])
    func aBackgroundDoubleClickDoesNothingWhileTheSettingIsOff(mode: BrowserViewMode) async throws {
        let fixture = try await Fixture(environment: testEnvironment, mode: mode, goesUp: false)
        defer { fixture.close() }
        let pane = fixture.controller.panes[0]
        let origin = pane.location

        try fixture.doubleClickBackground(of: pane)
        await pane.browser.directoryReads.task?.value

        #expect(pane.location == origin)
        #expect(fixture.tree.snapshot() == fixture.before)
    }

    @Test func aDoubleClickOnARowIsNotTheBackground() async throws {
        let fixture = try await Fixture(environment: testEnvironment, mode: .list, goesUp: true)
        defer { fixture.close() }
        let pane = fixture.controller.panes[0]
        let origin = pane.location
        let outline = pane.browser.outlineView
        try #require(outline.numberOfRows > 0)
        let row = outline.rect(ofRow: 0)

        outline.handleBackgroundDoubleClick(at: NSPoint(x: row.maxX - 1, y: row.midY))
        await pane.browser.directoryReads.task?.value

        #expect(pane.location == origin)
    }

    @Test func aNativeRowActionThatRemovesTheRowCannotAlsoOpenItsParent() throws {
        let window = OutlineClickWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
                                        styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let outline = FileOutlineView(copies: testEnvironment.services.copies)
        let column = NSTableColumn(identifier: .init("name"))
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        window.contentView = outline
        outline.dataSource = window
        outline.target = window
        outline.doubleAction = #selector(OutlineClickWindow.removeClickedRow(_:))
        outline.reloadData()
        window.makeFirstResponder(outline)
        var backgroundClicks = 0
        outline.onBackgroundDoubleClick = {
            backgroundClicks += 1
            return true
        }
        let row = outline.rect(ofRow: 0)
        let point = outline.convert(NSPoint(x: column.width / 2, y: row.midY), to: nil)
        try #require(outline.row(at: outline.convert(point, from: nil)) == 0)

        try window.doubleClick(at: point, in: outline)
        #expect(outline.numberOfRows == 0)
        #expect(backgroundClicks == 0)
        try window.doubleClick(at: point, in: outline)
        #expect(backgroundClicks == 1)
    }

    /// Supplies mouse-up to AppKit's tracking loop inside this headless window.
    @MainActor private final class OutlineClickWindow: NSWindow, NSOutlineViewDataSource {
        private var mouseUp: NSEvent?
        private let item = NSObject()
        private var hasRow = true

        func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int { item == nil && hasRow ? 1 : 0 }
        func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any { self.item }
        func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool { false }

        @objc func removeClickedRow(_ outline: NSOutlineView) {
            guard outline.clickedRow == 0 else { return }
            hasRow = false
            outline.reloadData()
        }

        func doubleClick(at point: NSPoint, in outline: FileOutlineView) throws {
            for count in 1...2 {
                func event(_ type: NSEvent.EventType) throws -> NSEvent {
                    try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: windowNumber,
                                                    context: nil, eventNumber: count, clickCount: count, pressure: 1))
                }
                mouseUp = try event(.leftMouseUp)
                outline.mouseDown(with: try event(.leftMouseDown))
                mouseUp = nil
            }
        }

        override func nextEvent(matching mask: NSEvent.EventTypeMask, until expiration: Date?,
                                inMode mode: RunLoop.Mode, dequeue deqFlag: Bool) -> NSEvent? {
            if mask.contains(.leftMouseUp), let mouseUp {
                if deqFlag { self.mouseUp = nil }
                return mouseUp
            }
            return super.nextEvent(matching: mask, until: expiration, inMode: mode, dequeue: deqFlag)
        }
    }

    @Test func aDoubleClickOnTheGalleryBackgroundBesideThePreviewGoesUp() async throws {
        let fixture = try await Fixture(environment: testEnvironment, mode: .gallery, goesUp: true)
        defer { fixture.close() }
        let pane = fixture.controller.panes[0]
        let origin = pane.location
        let root = try #require(pane.browser.presentations.galleryController?.view as? GalleryRootView)
        let superview = try #require(root.superview)
        root.layoutSubtreeIfNeeded()
        let background = try #require(stride(from: root.bounds.minY + 1, to: root.bounds.maxY, by: 8).lazy.flatMap { y in
            stride(from: root.bounds.minX + 1, to: root.bounds.maxX, by: 8).lazy.map { NSPoint(x: $0, y: y) }
        }.first { root.hitTest(superview.convert($0, from: root)) === root })

        root.mouseDown(with: try Self.doubleClick(at: root.convert(background, to: nil), in: try #require(root.window)))
        await pane.browser.directoryReads.task?.value

        #expect(pane.location.standardizedFileURL.fileViewKey == origin.deletingLastPathComponent().standardizedFileURL.fileViewKey)
    }

    private static func doubleClick(at point: NSPoint, in window: NSWindow) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [], timestamp: 0,
                                        windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 2, pressure: 1))
    }

    @Test func theCenterOfAnEmptyGalleryGoesUpAndAPopulatedPreviewKeepsItsClicks() async throws {
        let fixture = try await Fixture(environment: testEnvironment, mode: .gallery, goesUp: true)
        defer { fixture.close() }
        let pane = fixture.controller.panes[0]
        let gallery = try #require(pane.browser.presentations.galleryController)
        let root = try #require(gallery.view as? GalleryRootView)
        let parent = try #require(root.superview)
        let window = try #require(root.window)
        window.contentView?.layoutSubtreeIfNeeded()
        let point = NSPoint(x: root.bounds.midX, y: root.bounds.midY)
        let inParent = parent.convert(point, from: root)
        let event = try Self.doubleClick(at: root.convert(point, to: nil), in: window)
        let origin = pane.location
        try #require(gallery.previewed != nil)
        #expect(root.hitTest(inParent) !== root)
        root.mouseDown(with: event)
        #expect(pane.location == origin)

        let empty = fixture.tree.url("left/empty")
        fixture.controller.go(.folder(empty), in: pane)
        await pane.browser.directoryReads.task?.value
        pane.browser.setMode(.gallery, remember: false)
        window.contentView?.layoutSubtreeIfNeeded()
        try #require(pane.location.fileViewKey == empty.fileViewKey && gallery.entries.isEmpty)
        let browser = pane.browser.view
        let browserParent = try #require(browser.superview)
        let hit = try #require(browser.hitTest(browserParent.convert(point, from: root)))
        #expect(hit === root)
        for label in root.subviews.compactMap({ $0 as? NSTextField }) {
            let center = NSPoint(x: label.frame.midX, y: label.frame.midY)
            #expect(root.hitTest(parent.convert(center, from: root)) === root)
        }
        hit.mouseDown(with: event)
        await pane.browser.directoryReads.task?.value
        #expect(pane.location.standardizedFileURL.fileViewKey == empty.deletingLastPathComponent().standardizedFileURL.fileViewKey)
        #expect(pane.browser.selectedURLs.map { $0.standardizedFileURL.fileViewKey } == [empty.standardizedFileURL.fileViewKey])
        pane.browser.setMode(.gallery, remember: false)
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(gallery.previewed?.url.standardizedFileURL.fileViewKey == empty.standardizedFileURL.fileViewKey)
        #expect(root.hitTest(inParent) !== root)
        #expect(fixture.tree.snapshot() == fixture.before)
    }

    @Test func searchResultsHaveNoEnclosingFolderToOpen() async throws {
        let fixture = try await Fixture(environment: testEnvironment, mode: .list, goesUp: true)
        defer { fixture.close() }
        let pane = fixture.controller.panes[0]
        let origin = pane.location
        pane.browser.showResults([try #require(FileEntry(url: fixture.tree.url("left/child/item.txt")))], total: 1)

        try fixture.doubleClickBackground(of: pane)
        await pane.browser.directoryReads.task?.value

        #expect(pane.location == origin)
        #expect(pane.browser.isShowingResults)
    }

    @MainActor private final class Fixture {
        let tree: TestTree
        let before: [String]
        let controller: BrowserWindowController

        init(environment: IndependentEnvironment, mode: BrowserViewMode, goesUp: Bool) async throws {
            _ = NSApplication.shared
            tree = try TestTree("left/child/item.txt", "left/empty/", "left/sibling.txt", "right/child/item.txt", "right/sibling.txt")
            before = tree.snapshot()
            let services = BrowserServices.configured(transfers: environment.services.transfers, visits: environment.services.visits,
                                                      windows: .headless, remote: environment.services.remote,
                                                      containers: environment.services.containers,
                                                      containerStore: environment.services.containerStore,
                                                      clipboard: environment.services.clipboard)
            services.preferences.doubleClickBackgroundOpensParent = goesUp
            controller = BrowserWindowController(location: tree.url("left/child"), secondPane: tree.url("right/child"),
                                                 services: services)
            controller.split.splitView.autosaveName = nil
            controller.window?.setFrameAutosaveName("")
            for pane in controller.panes {
                await pane.browser.directoryReads.task?.value
                pane.browser.setMode(mode, remember: false)
            }
        }

        func doubleClickBackground(of pane: Pane) throws {
            let browser = pane.browser
            switch browser.mode {
            case .list:
                let outline = browser.outlineView
                let below = outline.numberOfRows > 0 ? outline.rect(ofRow: outline.numberOfRows - 1).maxY + 4 : 4
                outline.handleBackgroundDoubleClick(at: NSPoint(x: 4, y: below))
            case .grid:
                try #require(browser.presentations.gridController).doubleClicked(at: NSPoint(x: 4, y: 100_000))
            case .gallery:
                try #require(browser.presentations.galleryController).doubleClicked(at: NSPoint(x: 100_000, y: 4))
            default:
                Issue.record("No background double-click in \(browser.mode)")
            }
        }

        func close() {
            controller.close()
            controller.window?.contentViewController = nil
        }
    }
}
