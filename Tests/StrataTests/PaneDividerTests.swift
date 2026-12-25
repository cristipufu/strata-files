import AppKit
import Testing
@testable import Strata
@testable import StrataAI
@testable import StrataConnections
@testable import StrataDev
@testable import StrataFiles
@testable import StrataQueue
@testable import StrataModel
@testable import StrataSearch

struct PaneDividerTests {
    let testEnvironment: IndependentEnvironment

    init() throws { testEnvironment = try IndependentEnvironment() }

    @Test(arguments: [BrowserViewMode.columns, .treemap, .list, .grid, .gallery])
    func closingTheOtherPaneKeepsItsDividerOutOfTheSharedFooter(_ mode: BrowserViewMode) async throws {
        let first = PaneHostViewController(browser: BrowserViewController(services: testEnvironment.services))
        first.browser.setMode(mode, remember: false)
        let controller = MainSplitViewController(firstPane: first, services: first.browser.services)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1240, height: 780),
                              styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.contentViewController = controller
        controller.status.text = "38 items · 1 selected · 285 GB available"
        defer { window.contentViewController = nil }

        func layout() async {
            await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
            window.contentView?.layoutSubtreeIfNeeded()
        }
        for width in [1240.0, 960.0, 1240.0] {
            window.setContentSize(NSSize(width: width, height: 780))
            let second = PaneHostViewController(browser: BrowserViewController(services: testEnvironment.services))
            second.browser.setMode(mode, remember: false)
            controller.panes.add(second)
            controller.status.isHidden = true
            first.setStatus(BrowserFooter(details: "First pane"))
            second.setStatus(BrowserFooter(details: "Second pane"))
            await layout()
            #expect(controller.panes.splitViewItems.count == 2)

            controller.panes.remove(second)
            controller.status.isHidden = false
            first.setStatus(nil)
            await layout()
            let panes = controller.panes.view.convert(controller.panes.view.bounds, to: controller.view)
            let footer = controller.status.view.convert(controller.status.view.bounds, to: controller.view)
            #expect(controller.panes.splitViewItems.count == 1)
            try #require(panes.height > 100 && footer.height == 28)
            #expect(!panes.intersects(footer), "The pane split view must end above the shared footer, including its cached divider.")
        }
    }

    @Test func dividerStaysBetweenTheToolbarAndSharedFooter() throws {
        let panes = PaneContainerViewController(first: PaneHostViewController(browser: BrowserViewController(services: testEnvironment.services)))
        let split = panes.splitView
        split.frame = NSRect(x: 0, y: 0, width: 600, height: 400)

        // The toolbar, search bar and footer change these insets. Render the actual divider without an opaque
        // browser covering it, as Columns and Disk Usage leave the shared footer exposed.
        for (top, bottom) in [(66.0, 46.0), (96.0, 72.0), (0.0, 28.0), (0.0, 0.0)] {
            split.additionalSafeAreaInsets = NSEdgeInsets(top: top, left: 0, bottom: bottom, right: 0)
            split.layoutSubtreeIfNeeded()
            let image = NSImage(size: split.bounds.size)
            image.lockFocusFlipped(true)
            NSColor.magenta.setFill()
            split.bounds.fill()
            split.drawDivider(in: NSRect(x: 300, y: 0, width: 1, height: 400))
            image.unlockFocus()
            let data = try #require(image.tiffRepresentation)
            let bitmap = try #require(NSBitmapImageRep(data: data))
            let scale = CGFloat(bitmap.pixelsWide) / split.bounds.width
            func isBackground(at y: CGFloat) throws -> Bool {
                let color = try #require(bitmap.colorAt(x: Int(300.5 * scale), y: Int(y * scale))?
                    .usingColorSpace(.deviceRGB))
                let background = try #require(bitmap.colorAt(x: Int(298 * scale), y: Int(y * scale))?
                    .usingColorSpace(.deviceRGB))
                return abs(color.redComponent - background.redComponent) < 0.001
                    && abs(color.greenComponent - background.greenComponent) < 0.001
                    && abs(color.blueComponent - background.blueComponent) < 0.001
            }

            #expect(try !isBackground(at: split.safeAreaRect.midY))
            if top > 0 { #expect(try isBackground(at: top / 2)) }
            if bottom > 0 { #expect(try isBackground(at: split.bounds.height - bottom / 2)) }
        }
    }

    @Test func draggingTheDividerNearTheMiddleMakesBothPanesTheSameWidth() async throws {
        let (window, panes) = try await twoPanes(width: 1001)
        defer { window.contentViewController = nil }
        let even: CGFloat = 500, snap = PaneContainerViewController.snapDistance
        for position in [even - snap, even + snap, even + 1] {
            panes.splitView.setPosition(400, ofDividerAt: 0)
            #expect(widths(panes) == [400, 600])
            panes.splitView.setPosition(position, ofDividerAt: 0)
            #expect(widths(panes) == [500, 500], "\(position)")
        }
        for position in [even - snap - 1, even + snap + 1] {
            panes.splitView.setPosition(position, ofDividerAt: 0)
            let expected: [CGFloat] = [position, 1000 - position]
            #expect(widths(panes) == expected)
        }
        panes.splitView.setPosition(100, ofDividerAt: 0)
        #expect(widths(panes) == [300, 700], "A pane keeps its minimum width.")
    }

    @Test func doubleClickingOnlyTheDividerMakesBothPanesTheSameWidth() async throws {
        let (window, panes) = try await twoPanes(width: 1001)
        defer { window.contentViewController = nil }
        panes.splitView.setPosition(400, ofDividerAt: 0)
        func doubleClick(x: CGFloat) throws {
            let point = panes.splitView.convert(NSPoint(x: x, y: 300), to: nil)
            panes.splitView.mouseDown(with: try #require(NSEvent.mouseEvent(
                with: .leftMouseDown, location: point, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 2, pressure: 1)))
        }
        // A double-click a pane doesn't handle reaches the split view too.
        try doubleClick(x: 200)
        try doubleClick(x: 700)
        #expect(widths(panes) == [400, 600])
        try doubleClick(x: 400.5)
        #expect(widths(panes) == [500, 500])
    }

    @Test func stackedPanesDivideTheVisibleHeightAndKeepTheDividerWhenSwapped() async throws {
        let (window, panes) = try await twoPanes(width: 1001)
        defer { window.contentViewController = nil }
        let split = panes.splitView
        split.additionalSafeAreaInsets.top = 59
        split.layoutSubtreeIfNeeded()
        panes.isStacked = true
        func heights() -> [CGFloat] {
            split.layoutSubtreeIfNeeded()
            return panes.splitViewItems.map { $0.viewController.view.safeAreaRect.height }
        }
        try #require(!split.isVertical && heights() == [270, 270])
        split.setPosition(329 - PaneContainerViewController.snapDistance, ofDividerAt: 0)
        #expect(heights() == [270, 270])
        split.setPosition(20, ofDividerAt: 0)
        #expect(heights() == [150, 390])
        split.setPosition(590, ofDividerAt: 0)
        #expect(heights() == [390, 150])
        split.setPosition(279, ofDividerAt: 0)
        #expect(heights() == [220, 320])
        let first = panes.splitViewItems[0].viewController
        #expect(panes.moveAcross(first))
        #expect(heights() == [220, 320])
        #expect(first.view.convert(first.view.bounds, to: split).minY == 280)

        func doubleClick(y: CGFloat) throws {
            let point = split.convert(NSPoint(x: 200, y: y), to: nil)
            split.mouseDown(with: try #require(NSEvent.mouseEvent(
                with: .leftMouseDown, location: point, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 2, pressure: 1)))
        }
        try doubleClick(y: 345)
        #expect(heights() == [220, 320])
        try doubleClick(y: 279.5)
        #expect(heights() == [270, 270])
        panes.isStacked = false
        #expect(widths(panes) == [500, 500])
        split.setPosition(10, ofDividerAt: 0)
        #expect(widths(panes) == [300, 700])
    }

    @Test(arguments: [0, 1]) func swappingThePanesLeavesTheDividerWhereItIs(moving: Int) async throws {
        let (window, panes) = try await twoPanes(width: 1001)
        defer { window.contentViewController = nil }
        panes.splitView.setPosition(400, ofDividerAt: 0)
        let hosts = panes.splitViewItems.map(\.viewController)
        for order in [[1, 0], [0, 1]] {
            #expect(panes.moveAcross(hosts[moving]))
            #expect(panes.splitView.arrangedSubviews.elementsEqual(order.map { hosts[$0].view }) { $1.isDescendant(of: $0) })
            #expect(widths(panes) == [400, 600])
            let edges = panes.splitView.arrangedSubviews.map(\.frame.minX)
            #expect(edges == [0, 401], "The first pane is drawn on the left.")
        }
        panes.splitView.setPosition(100, ofDividerAt: 0)
        #expect(widths(panes) == [300, 700], "Each pane keeps its minimum width.")
        panes.remove(hosts[1])
        #expect(!panes.moveAcross(hosts[0]))
        #expect(panes.splitViewItems.map(\.viewController).elementsEqual([hosts[0]]) { $0 === $1 })
    }

    @Test func swappingAfterAResizePreservesANearCenterDivider() async throws {
        let (window, panes) = try await twoPanes(width: 1201)
        defer { window.contentViewController = nil }
        let split = panes.splitView, snap = PaneContainerViewController.snapDistance
        split.setPosition(600 - snap - 1, ofDividerAt: 0)
        split.layoutSubtreeIfNeeded()
        // A resize can bring an off-center divider inside the range where a drag would snap.
        window.setContentSize(NSSize(width: 841, height: 600))
        window.contentView?.layoutSubtreeIfNeeded()
        let before = widths(panes)
        try #require(before[0] < before[1] && before[1] - before[0] <= 2 * snap)
        #expect(panes.moveAcross(panes.splitViewItems[1].viewController))
        #expect(widths(panes) == before)
        split.setPosition(before[0], ofDividerAt: 0)
        #expect(widths(panes) == [420, 420])
    }

    private func twoPanes(width: CGFloat) async throws -> (NSWindow, PaneContainerViewController) {
        func pane() -> PaneSideViewController {
            let browser = BrowserViewController(services: testEnvironment.services)
            return PaneSideViewController(host: PaneHostViewController(browser: browser))
        }
        let panes = PaneContainerViewController(first: pane())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 600), styleMask: [.titled, .resizable],
                              backing: .buffered, defer: false)
        window.contentViewController = panes
        window.setContentSize(NSSize(width: width, height: 600))
        panes.add(pane())
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        window.contentView?.layoutSubtreeIfNeeded()
        try #require(widths(panes) == [(width - 1) / 2, (width - 1) / 2], "A new second pane starts as an even split.")
        return (window, panes)
    }

    private func widths(_ panes: PaneContainerViewController) -> [CGFloat] {
        panes.splitView.layoutSubtreeIfNeeded()
        return panes.splitView.arrangedSubviews.map { $0.frame.width.rounded() }
    }
}
