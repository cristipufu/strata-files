import AppKit
import Testing
@testable import Strata
@testable import StrataPreviews

struct ImageComparisonTests {
    @Test func zoomAndPanFollowInBothDirectionsAndKeepTheSourceSelection() async throws {
        let tree = try TestTree("left/photo.png", "right/photo.png", "right/other.txt")
        try TestPictures.blank(1024).write(to: tree.url("left/photo.png"))
        try TestPictures.blank(2048).write(to: tree.url("right/photo.png"))
        var shown: [NSPanel] = [], windows = BrowserWindows.headless
        windows.preview = { panel, _ in shown.append(panel); return true }
        let environment = try PreviewEnvironment(tree, windows: windows)
        let owner = BrowserWindowController(location: tree.url("left"), secondPane: tree.url("right"), services: environment.services)
        defer { owner.window?.close() }
        let left = owner.panes[0].browser, right = owner.panes[1].browser
        await left.directoryReads.task?.value
        await right.directoryReads.task?.value
        left.select([tree.url("left/photo.png")])
        right.select([tree.url("right/photo.png")])
        let command = StrataCommand.compareImages.menuItem()
        #expect(owner.validateMenuItem(command))
        owner.compareImages(nil)
        let paired = try #require(owner.imageComparison.comparison)
        let panel = try #require(shown.first)
        panel.contentView?.layoutSubtreeIfNeeded()
        await paired.left.loadingTask?.value
        await paired.right.loadingTask?.value
        panel.contentView?.layoutSubtreeIfNeeded()
        let first = paired.left.viewport, second = paired.right.viewport
        try #require(first.position != nil && second.position != nil)
        let actions = try #require(panel.contentViewController as? ImageComparisonController)
        actions.biggerIcons(nil)
        first.step(larger: true)
        checkLinked(first, second)
        let origin = NSPoint(x: first.contentView.bounds.origin.x + 45, y: first.contentView.bounds.origin.y + 30)
        first.contentView.scroll(to: origin)
        first.reflectScrolledClipView(first.contentView)
        checkLinked(first, second)
        second.actualSize()
        checkLinked(second, first)
        second.fit()
        #expect(first.fitsWindow && second.fitsWindow)
        #expect(left.selectedURLs == [tree.url("left/photo.png")] && right.selectedURLs == [tree.url("right/photo.png")])
        #expect(shown.count == 1 && !panel.isVisible)
        right.select([tree.url("right/other.txt")])
        #expect(owner.imageComparison.panel == nil && !owner.validateMenuItem(command))
        #expect(!paired.left.canZoom && !paired.right.canZoom)
        owner.compareImages(nil)
        #expect(shown.count == 1)
    }

    @Test func comparisonRefusesFileCommandsBeforeTheBrowserReceivesThem() throws {
        let tree = try TestTree("pictures/left.png", "pictures/right.png")
        let environment = try PreviewEnvironment(tree)
        let view = ImageComparisonView(left: tree.url("pictures/left.png"), right: tree.url("pictures/right.png"), prepare: { _ in })
        defer { view.stop() }
        let controller = ImageComparisonController(view, clipboard: environment.services.clipboard)
        let browser = PreviewEditingSpy()
        controller.nextResponder = browser
        for command in [StrataCommand.moveToTrash, .renameSelection, .moveToOtherPane, .ejectVolume, .askStrata, .compareWithOtherPane, .container(.stop)] {
            #expect(!controller.validateMenuItem(command.menuItem()))
            #expect(controller.tryToPerform(command.action, with: nil))
        }
        #expect(browser.calls == 0)
        #expect(TestTree.listing(of: tree.url("pictures")) == ["left.png", "right.png"])
    }

    private func checkLinked(_ first: ImageViewport, _ second: ImageViewport) {
        guard let source = first.position, let peer = second.position else { Issue.record("A linked image is missing"); return }
        #expect(abs(source.relativeScale - peer.relativeScale) < 0.02)
        #expect(abs(source.center.x - peer.center.x) < 0.015)
        #expect(abs(source.center.y - peer.center.y) < 0.015)
    }

    @Test func normalizedCoordinatesWorkAcrossLandscapeAndPortraitAndRejectInvalidInput() throws {
        let bitmap = try #require(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage())
        let wide = ImageViewport(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        let tall = ImageViewport(frame: wide.frame)
        wide.show(bitmap, pixelSize: CGSize(width: 2000, height: 400))
        tall.show(bitmap, pixelSize: CGSize(width: 400, height: 2000))
        let chosen = ImageViewport.Position(fit: false, relativeScale: 16, center: CGPoint(x: 0.62, y: 0.69))
        wide.follow(chosen)
        tall.follow(chosen)
        checkLinked(wide, tall)
        let before = try #require(tall.position)
        #expect(abs(before.center.x - 0.62) < 0.015 && abs(before.center.y - 0.69) < 0.015)
        tall.follow(.init(fit: false, relativeScale: .infinity, center: .zero))
        tall.follow(.init(fit: false, relativeScale: 1, center: CGPoint(x: CGFloat.nan, y: 1)))
        #expect(tall.position == before)
    }

    @Test func aLateImageAdoptsTheChosenRegionAndClosingCancelsAHeldRead() async throws {
        let tree = try TestTree("a.png", "b.png")
        try TestPictures.blank(1024).write(to: tree.url("a.png"))
        try TestPictures.blank(2048).write(to: tree.url("b.png"))
        let second = tree.url("b.png"), gate = PreviewReadGate<Void>()
        let comparison = ImageComparisonView(left: tree.url("a.png"), right: second) { url in
            if url == second { try await gate.read() }
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 600), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = comparison
        defer { comparison.stop(); window.close() }
        comparison.layoutSubtreeIfNeeded()
        await comparison.left.loadingTask?.value
        await gate.waitUntilStarted()
        comparison.left.viewport.step(larger: true)
        gate.finish(.success(()))
        await comparison.right.loadingTask?.value
        comparison.layoutSubtreeIfNeeded()
        checkLinked(comparison.left.viewport, comparison.right.viewport)

        let late = PreviewReadGate<Void>()
        let retiring = ImageComparisonView(left: tree.url("a.png"), right: second) { url in
            if url == second { try await late.read() }
        }
        await late.waitUntilStarted()
        let pending = try #require(retiring.right.loadingTask)
        retiring.stop()
        late.finish(.success(()))
        await pending.value
        #expect(pending.isCancelled && !retiring.right.canZoom && !window.isVisible)
    }

    @Test func comparingAProviderImageFetchesOnlyTheChosenFileAndDropsALateResult() async throws {
        let tree = try TestTree("copy/a.png", "copy/other.png", "local/b.png", "local/change.txt")
        let bytes = try TestPictures.blank(256), chosen = tree.url("copy/a.png")
        try bytes.write(to: tree.url("local/b.png"))
        let gate = PreviewReadGate<Void>()
        let provider = PreviewTestProvider(root: tree.url("copy"), files: ["a.png": bytes, "other.png": bytes], gates: ["a.png": gate])
        let environment = try PreviewEnvironment(tree, providers: [provider])
        let owner = BrowserWindowController(location: tree.url("copy"), secondPane: tree.url("local"), services: environment.services)
        defer { owner.window?.close() }
        let left = owner.panes[0].browser, right = owner.panes[1].browser
        await left.directoryReads.task?.value
        await right.directoryReads.task?.value
        left.select([chosen])
        right.select([tree.url("local/b.png")])
        owner.compareImages(nil)
        let view = try #require(owner.imageComparison.comparison)
        let request = try #require(view.left.loadingTask)
        await gate.waitUntilStarted()
        right.select([tree.url("local/change.txt")])
        gate.finish(.success(()))
        await request.value
        #expect(request.isCancelled && !view.left.canZoom && owner.imageComparison.panel == nil)
        #expect(provider.fetched == [chosen] && provider.isPlaceholder(tree.url("copy/other.png")))
    }

    @Test func theQuickLookActionsMenuKeepsBothImagesItWasBuiltFor() async throws {
        let tree = try TestTree("a/left.png", "b/one.png", "b/two.png")
        let bytes = try TestPictures.blank(256)
        for path in ["a/left.png", "b/one.png", "b/two.png"] { try bytes.write(to: tree.url(path)) }
        let environment = try PreviewEnvironment(tree)
        let owner = BrowserWindowController(location: tree.url("a"), secondPane: tree.url("b"), services: environment.services)
        defer { owner.window?.close() }
        let left = owner.panes[0].browser, right = owner.panes[1].browser
        await left.directoryReads.task?.value
        await right.directoryReads.task?.value
        left.select([tree.url("a/left.png")])
        right.select([tree.url("b/one.png")])
        let preview = environment.services.previews
        preview.show(try #require(left.selectedEntries.first), from: left, present: false)
        let content = try #require(preview.content)
        let menu = content.controls.actionMenu()
        let old = try #require(menu.items.first { $0.title == StrataCommand.compareImages.title })
        #expect(old.isEnabled)
        right.select([tree.url("b/two.png")])
        content.controls.run(old)
        #expect(owner.imageComparison.panel == nil)
        right.select([tree.url("b/one.png")])
        content.controls.run(old)
        #expect(owner.imageComparison.panel == nil)
        content.compareImages(nil)
        #expect(owner.imageComparison.pair?.right == tree.url("b/one.png"))
        #expect(owner.imageComparison.panel?.isVisible == false)
    }

    @Test func swappingThePanesClosesAComparisonThatShowsThemTheOldWayRound() async throws {
        let tree = try TestTree("a/left.png", "b/right.png")
        let bytes = try TestPictures.blank(256)
        for path in ["a/left.png", "b/right.png"] { try bytes.write(to: tree.url(path)) }
        let environment = try PreviewEnvironment(tree)
        let owner = BrowserWindowController(location: tree.url("a"), secondPane: tree.url("b"), services: environment.services)
        defer { owner.window?.close() }
        for pane in owner.panes { await pane.browser.directoryReads.task?.value }
        owner.panes[0].browser.select([tree.url("a/left.png")])
        owner.panes[1].browser.select([tree.url("b/right.png")])
        owner.compareImages(nil)
        try #require(owner.imageComparison.pair?.left == tree.url("a/left.png"))
        owner.swapPanes(nil)
        #expect(owner.imageComparison.panel == nil)
        owner.compareImages(nil)
        #expect(owner.imageComparison.pair?.left == tree.url("b/right.png") && owner.imageComparison.pair?.right == tree.url("a/left.png"))
    }

    @Test func aDeclinedComparisonCannotCloseOneOpenedDuringPresentation() async throws {
        let tree = try TestTree("a/left.png", "b/one.png", "b/two.png")
        var windows = BrowserWindows.headless
        var replace: (() -> Void)?
        windows.preview = { _, _ in
            guard let replacement = replace else { return true }
            replace = nil
            replacement()
            return false
        }
        let env = try PreviewEnvironment(tree, windows: windows)
        let owner = BrowserWindowController(location: tree.url("a"), secondPane: tree.url("b"), services: env.services)
        defer { owner.window?.close() }
        let left = owner.panes[0].browser, right = owner.panes[1].browser
        await left.directoryReads.task?.value
        await right.directoryReads.task?.value
        left.select([tree.url("a/left.png")])
        right.select([tree.url("b/one.png")])
        replace = {
            right.select([tree.url("b/two.png")])
            owner.compareImages(nil)
        }
        owner.compareImages(nil)
        #expect(owner.imageComparison.pair?.right == tree.url("b/two.png"))
        #expect(owner.imageComparison.panel?.isVisible == false)
    }

    @Test func declinedPresentationAndIneligibleSelectionsLeaveNoComparison() async throws {
        let tree = try TestTree("a/pic.png", "a/note.txt", "b/pic.png")
        var requests = 0, windows = BrowserWindows.headless
        windows.preview = { _, _ in requests += 1; return false }
        let environment = try PreviewEnvironment(tree, windows: windows)
        let owner = BrowserWindowController(location: tree.url("a"), services: environment.services)
        defer { owner.window?.close() }
        await owner.browser.directoryReads.task?.value
        owner.browser.select([tree.url("a/pic.png")])
        owner.compareImages(nil)
        #expect(requests == 0)
        owner.toggleDualPane(at: tree.url("b"))
        await owner.panes[1].browser.directoryReads.task?.value
        owner.panes[1].browser.select([tree.url("b/pic.png")])
        owner.panes[0].browser.select([tree.url("a/pic.png"), tree.url("a/note.txt")])
        owner.compareImages(nil)
        #expect(requests == 0)
        owner.panes[0].browser.select([tree.url("a/pic.png")])
        owner.compareImages(nil)
        #expect(requests == 1 && owner.imageComparison.comparison == nil && owner.imageComparison.panel == nil)
    }
}
