import AppKit
import CNativeDrawingTestSupport
import Testing
@testable import Strata
@testable import StrataDev
@testable import StrataFiles

/// AppKit asks an existing view for geometry on a drawing thread. Hold the view on the main actor
/// until that read ends. Only nonisolated properties are available to the Swift callback.
@MainActor enum NativeGeometryProbe {
    static func check<View: NSView>(_ view: View, _ read: @escaping @Sendable (View) -> Bool) async -> Bool {
        defer { withExtendedLifetime(view) {} }
        return await withCheckedContinuation { result in
            STProbeViewGeometry(view) { @Sendable borrowed in
                guard !Thread.isMainThread, let borrowed = borrowed as? View else { return result.resume(returning: false) }
                result.resume(returning: read(borrowed))
            }
        }
    }

    static func opaque<View: NSView>(_ view: View, swift: @escaping @Sendable (View) -> Bool) async -> Bool {
        await check(view) { swift($0) && STReadViewIsOpaque($0) }
    }
}

@MainActor struct NativeViewGeometryTests {
    @Test func aDragPreviewOrEditorCannotBeRestoredWithoutItsSession() throws {
        _ = NSApplication.shared
        let archive = NSKeyedArchiver(requiringSecureCoding: true)
        archive.finishEncoding()
        let coder = try NSKeyedUnarchiver(forReadingFrom: archive.encodedData)
        defer { coder.finishDecoding() }
        let views: [NSView.Type] = [TabDropFolders.self, TabDropParentRow.self]
        for view in views {
            #expect(view.init(coder: coder) == nil)
        }
        let editor: NSWindowController.Type = RemoteEditPanel.self
        #expect(editor.init(coder: coder) == nil)
    }

    @Test func dragCoordinateConversionReadsColumnsAndTheirAncestorsOffMain() async throws {
        let tree = try TestTree("folder/item.txt")
        let environment = try IndependentEnvironment()
        let browser = BrowserViewController(services: environment.services)
        browser.view.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        browser.load(tree.root)
        await browser.directoryReads.task?.value
        browser.setMode(.columns, remember: false)
        let pane = try #require(descendants(browser.columns.view, as: ColumnPane.self).first)
        await pane.directoryReads.task?.value
        browser.view.layoutSubtreeIfNeeded()
        let rect = NSRect(x: 4, y: 8, width: 12, height: 16)
        let expected = pane.convert(rect, to: nil)
        let matches = await NativeGeometryProbe.check(pane) { view in
            view.isFlipped && STReadViewIsFlipped(view) && STConvertViewRect(view, rect) == expected
        }
        #expect(matches)
        browser.stopBackgroundWork()
        #expect(tree.snapshot() == ["folder/", "folder/item.txt"])
        withExtendedLifetime(environment) {}
    }

    @Test func constantGeometryCanBeReadThroughSwiftAndObjectiveCOffMain() async throws {
        let environment = try IndependentEnvironment()
        let grid = GridItemView(), strip = ColumnStripView(), flipped = FlippedView()
        let badge = GitStatusBadge(), branch = GitBranchPill(clipboard: environment.services.clipboard)
        let preview = ColumnPreviewPane(thumbnails: environment.services.thumbnails, itemInfo: environment.services.itemInfo)
        let flow = FlowView(spacing: 4, lineSpacing: 4), status = StatusItem(nil, "State"), shimmer = ShimmerView()
        let map = TreemapView(copies: environment.services.copies), tags = TagMenuView(tags: FinderTag.standard, applied: [:]) { _ in }
        let diff = DiffView(rows: [])
        func checkFlipped<View: NSView>(_ view: View, swift: @escaping @Sendable (View) -> Bool,
                                        sourceLocation: SourceLocation = #_sourceLocation) async {
            let flipped = await NativeGeometryProbe.check(view) { swift($0) && STReadViewIsFlipped($0) }
            #expect(flipped, sourceLocation: sourceLocation)
        }
        await checkFlipped(grid) { $0.isFlipped }
        await checkFlipped(strip) { $0.isFlipped }
        await checkFlipped(flipped) { $0.isFlipped }
        await checkFlipped(badge) { $0.isFlipped }
        await checkFlipped(branch) { $0.isFlipped }
        await checkFlipped(preview) { $0.isFlipped }
        await checkFlipped(flow) { $0.isFlipped }
        await checkFlipped(status) { $0.isFlipped }
        await checkFlipped(shimmer) { $0.isFlipped }
        await checkFlipped(map) { $0.isFlipped }
        await checkFlipped(tags) { $0.isFlipped }
        await checkFlipped(diff) { $0.isFlipped }
        let opaque = await NativeGeometryProbe.opaque(map) { $0.isOpaque }
        #expect(opaque)
        withExtendedLifetime(environment) {}
    }

    private func descendants<T: NSView>(_ view: NSView, as type: T.Type) -> [T] {
        (view as? T).map { [$0] } ?? view.subviews.flatMap { descendants($0, as: type) }
    }
}
