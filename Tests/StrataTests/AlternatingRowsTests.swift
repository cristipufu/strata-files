import AppKit
import Testing
@testable import Strata
@testable import StrataModel
@testable import StrataTheme

@MainActor struct AlternatingRowsTests {
    private func panes(in view: NSView) -> [ColumnPane] {
        (view as? ColumnPane).map { [$0] } ?? view.subviews.flatMap { panes(in: $0) }
    }

    @Test func rowsUpdateOnlyTheirEnvironmentWithoutReloadingOrLosingSelection() async throws {
        let tree = try TestTree("a.txt", "b.txt", "sub/c.txt", "sub/d.txt")
        let first = try IndependentEnvironment(), second = try IndependentEnvironment()
        let a = BrowserViewController(services: first.services), b = BrowserViewController(services: second.services)
        for browser in [a, b] {
            browser.view.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
            browser.load(tree.root)
            await browser.directoryReads.task?.value
            browser.outlineView.selectRowIndexes([1], byExtendingSelection: false)
        }
        let generation = a.directoryReads.generation, selection = a.selectedEntries.map(\.url)
        let firstRow = try #require(a.outlineView.rowView(atRow: 0, makeIfNecessary: true) as? ThemeRowView)
        let secondRow = try #require(a.outlineView.rowView(atRow: 1, makeIfNecessary: true) as? ThemeRowView)
        let otherRow = try #require(b.outlineView.rowView(atRow: 1, makeIfNecessary: true) as? ThemeRowView)
        #expect(!secondRow.alternating)
        first.preferences.alternatingRows = true
        #expect(!firstRow.alternating && secondRow.alternating && !otherRow.alternating)
        #expect(a.outlineView.showsAlternatingRows && !b.outlineView.showsAlternatingRows)
        #expect(a.directoryReads.generation == generation && a.selectedEntries.map(\.url) == selection)
        let reopened = Prefs(defaults: first.preferences.defaults, domainName: first.preferences.domainName)
        #expect(reopened.alternatingRows && !second.preferences.alternatingRows)
        a.applySort(.name, ascending: false)
        for index in 0..<a.outlineView.numberOfRows {
            let row = try #require(a.outlineView.rowView(atRow: index, makeIfNecessary: true) as? ThemeRowView)
            #expect(row.alternating == !index.isMultiple(of: 2))
        }
        a.setMode(.columns, remember: false)
        let root = try #require(panes(in: a.columns.view).first)
        let sub = try #require(root.entries.firstIndex { $0.name == "sub" })
        root.selectRow(sub)
        let deeper = try #require(panes(in: a.columns.view).first { $0.folder.fileViewKey == tree.url("sub").fileViewKey })
        await deeper.directoryReads.task?.value
        let row = try #require(deeper.tableView.rowView(atRow: 1, makeIfNecessary: true) as? ThemeRowView)
        #expect(row.alternating)
        a.setMode(.grid, remember: false)
        first.preferences.alternatingRows = false
        #expect(!a.outlineView.showsAlternatingRows)
        #expect(!secondRow.alternating && !row.alternating)
        a.setMode(.columns, remember: false)
        #expect(!row.alternating)
        #expect(tree.snapshot() == ["a.txt", "b.txt", "sub/", "sub/c.txt", "sub/d.txt"])
    }

    @Test func stripesAreInsetAndRoundedLikeFinder() {
        let stripe = ThemeRowView.stripe(in: NSRect(x: 0, y: 30, width: 300, height: 20))
        #expect(stripe.bounds == NSRect(x: 10, y: 30, width: 280, height: 20))
        #expect(!stripe.contains(NSPoint(x: 10.5, y: 30.5)) && stripe.contains(NSPoint(x: 150, y: 40)))
    }

    @Test func stripesGoOnBelowTheLastRowWithItsParity() {
        let last = NSRect(x: 0, y: 50, width: 300, height: 20)
        let below = FileOutlineView.emptyStripes(below: last, rows: 3, height: 20, in: NSRect(x: 0, y: 0, width: 300, height: 200))
        #expect(below.map(\.minY) == [70, 110, 150, 190])
        #expect(below.allSatisfy { $0.minX == 0 && $0.width == 300 && $0.height == 20 })
        let even = FileOutlineView.emptyStripes(below: last, rows: 4, height: 20, in: NSRect(x: 0, y: 0, width: 300, height: 200))
        #expect(even.map(\.minY) == [90, 130, 170])
        let scrolled = FileOutlineView.emptyStripes(below: last, rows: 3, height: 20, in: NSRect(x: 0, y: 125, width: 300, height: 40))
        #expect(scrolled.map(\.minY) == [110, 150])
        #expect(FileOutlineView.emptyStripes(below: nil, rows: 0, height: 20, in: NSRect(x: 0, y: 0, width: 300, height: 200)).isEmpty)
        #expect(FileOutlineView.emptyStripes(below: last, rows: 3, height: 20, in: NSRect(x: 0, y: 0, width: 300, height: 60)).isEmpty)
    }
}

extension ColorThemeTests {
    @Test func alternatingRowsDrawThePaletteAndUseNativeColorsForSystemAndHighContrast() async throws {
        let saved = ThemeStyle.options, contrast = ThemeStyle.highContrast
        defer { ThemeStyle.apply(saved, windows: [], highContrast: contrast) }
        let tree = try TestTree("a", "b")
        testEnvironment.preferences.alternatingRows = true
        let browser = BrowserViewController(services: testEnvironment.services)
        browser.view.frame = NSRect(x: 0, y: 0, width: 800, height: 500)
        browser.load(tree.root)
        await browser.directoryReads.task?.value
        let row = try #require(browser.outlineView.rowView(atRow: 1, makeIfNecessary: true) as? ThemeRowView)
        try #require(row.alternating)
        for palette in ColorTheme.allCases {
            for name in [NSAppearance.Name.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua] {
                let highContrast = name == .accessibilityHighContrastAqua || name == .accessibilityHighContrastDarkAqua
                ThemeStyle.apply(.init(palette: palette), windows: [], highContrast: highContrast)
                let appearance = try #require(NSAppearance(named: name))
                row.appearance = appearance
                func sample(alternating: Bool) throws -> NSColor {
                    ThemeRowView.updateAlternatingRows(in: browser.outlineView, enabled: alternating)
                    let context = try #require(CGContext(data: nil, width: 40, height: 20, bitsPerComponent: 8, bytesPerRow: 160,
                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                    appearance.performAsCurrentDrawingAppearance {
                        NSGraphicsContext.saveGraphicsState()
                        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
                        row.drawBackground(in: NSRect(x: 0, y: 0, width: 40, height: 20))
                        NSGraphicsContext.restoreGraphicsState()
                    }
                    let bitmap = NSBitmapImageRep(cgImage: try #require(context.makeImage()))
                    return try #require(bitmap.colorAt(x: 20, y: 10)?.usingColorSpace(.deviceRGB))
                }
                let plain = try sample(alternating: false), actual = try sample(alternating: true)
                var stripe: NSColor?
                appearance.performAsCurrentDrawingAppearance { stripe = ThemeStyle.surface(.alternatingRow).usingColorSpace(.deviceRGB) }
                let color = try #require(stripe)
                // The stripe lies over the row's own background, as the native table draws it.
                func over(_ top: CGFloat, _ bottom: CGFloat) -> CGFloat {
                    let alpha = color.alphaComponent, below = plain.alphaComponent
                    let out = alpha + below * (1 - alpha)
                    return out == 0 ? 0 : (top * alpha + bottom * below * (1 - alpha)) / out
                }
                #expect(abs(actual.redComponent - over(color.redComponent, plain.redComponent)) < 0.02)
                #expect(abs(actual.greenComponent - over(color.greenComponent, plain.greenComponent)) < 0.02)
                #expect(abs(actual.blueComponent - over(color.blueComponent, plain.blueComponent)) < 0.02)
            }
        }
        #expect(tree.snapshot() == ["a", "b"])
    }
}
