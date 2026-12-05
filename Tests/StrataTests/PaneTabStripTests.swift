import AppKit
import Testing
@testable import Strata

@Suite(.serialized)
struct PaneTabStripTests {
    private final class Token {}

    private struct Fixture {
        let window: NSWindow
        let strip: PaneTabStrip
        let tokens: [Token]
        var ids: [ObjectIdentifier] { tokens.map(ObjectIdentifier.init) }
    }

    private func fixture(width: CGFloat = 600, count: Int, shown: Int = 0, focused: Bool = true) -> Fixture {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 60), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        let strip = PaneTabStrip(frame: NSRect(x: 0, y: 0, width: width, height: PaneTabStrip.height))
        window.contentView?.addSubview(strip)
        let tokens = (0..<count).map { _ in Token() }
        let items = tokens.enumerated().map {
            PaneTabItem(id: ObjectIdentifier($0.element), title: "Folder \($0.offset + 1)", symbol: "folder")
        }
        strip.show(items, shown: items[shown].id, focused: focused)
        strip.layoutSubtreeIfNeeded()
        return Fixture(window: window, strip: strip, tokens: tokens)
    }

    private func event(_ type: NSEvent.EventType, at point: NSPoint, in fixture: Fixture) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(with: type, location: fixture.strip.convert(point, to: nil), modifierFlags: [],
                                        timestamp: 0, windowNumber: fixture.window.windowNumber, context: nil,
                                        eventNumber: 0, clickCount: 1, pressure: 1))
    }

    private func click(_ point: NSPoint, in fixture: Fixture) throws {
        fixture.strip.mouseDown(with: try event(.leftMouseDown, at: point, in: fixture))
        fixture.strip.mouseUp(with: try event(.leftMouseUp, at: point, in: fixture))
    }

    private func center(_ rect: NSRect) -> NSPoint { NSPoint(x: rect.midX, y: rect.midY) }

    private func descendants(of view: NSView) -> [NSView] {
        view.subviews + view.subviews.flatMap(descendants(of:))
    }

    @Test func threeTabsShareTheWidthLeftOfTheNewButtonEqually() throws {
        let f = fixture(count: 3)
        let frames = try f.ids.map { try #require(f.strip.tabFrame($0)) }
        let expected = (600 - f.strip.newButtonFrame.width) / 3
        for (index, frame) in frames.enumerated() {
            #expect(abs(frame.width - expected) < 0.5)
            #expect(abs(frame.minX - expected * CGFloat(index)) < 0.5)
        }
        #expect(abs(frames[2].maxX - f.strip.newButtonFrame.minX) < 0.5)
    }

    @Test func manyTabsKeepTheirMinimumWidthScrollAndKeepTheShownTabInView() throws {
        let f = fixture(width: 300, count: 8, shown: 7)
        let visible = NSRect(x: 0, y: 0, width: 300 - f.strip.newButtonFrame.width, height: PaneTabStrip.height)
        let last = try #require(f.strip.tabFrame(f.ids[7]))
        #expect(try f.ids.allSatisfy { try #require(f.strip.tabFrame($0)).width == PaneTabStrip.minimumTabWidth })
        #expect(visible.insetBy(dx: -0.5, dy: 0).contains(last))
        let items = f.strip.items
        f.strip.show(items, shown: f.ids[0], focused: true)
        f.strip.layoutSubtreeIfNeeded()
        let first = try #require(f.strip.tabFrame(f.ids[0]))
        #expect(visible.insetBy(dx: -0.5, dy: 0).contains(first))
    }

    @Test func refreshingTabsPreservesManualScrollUntilAnotherTabIsSelected() throws {
        let f = fixture(width: 360, count: 18)
        let scroll = try #require(f.strip.subviews.compactMap { $0 as? NSScrollView }.first)
        scroll.contentView.scroll(to: NSPoint(x: 740, y: 0))
        scroll.reflectScrolledClipView(scroll.contentView)
        let origin = scroll.contentView.bounds.origin
        try #require(origin.x > 0)

        var items = f.strip.items
        f.strip.show(items, shown: f.ids[0], focused: true)
        #expect(scroll.contentView.bounds.origin == origin)
        items[2].title = "Renamed"
        f.strip.show(items, shown: f.ids[0], focused: false)
        #expect(scroll.contentView.bounds.origin == origin)
        f.strip.show(items, shown: f.ids[1], focused: true)
        #expect(scroll.contentView.bounds.minX < origin.x)
    }

    @Test func aSingleTabHasNoCloseButtonAndEachOfTwoHasOne() throws {
        let single = fixture(count: 1)
        #expect(single.strip.closeButtonFrame(single.ids[0]) == nil)
        let tab = try #require(single.strip.accessibilityChildren()?.first as? NSView)
        #expect(tab.accessibilityChildren()?.isEmpty == true)

        let two = fixture(count: 2)
        for id in two.ids { #expect(two.strip.closeButtonFrame(id) != nil) }
    }

    @Test func clicksSelectCloseAndOpenAndARightClickAsksForTheMenu() throws {
        let f = fixture(count: 3, shown: 1)
        var selected: [ObjectIdentifier] = [], closed: [ObjectIdentifier] = [], opened = 0, asked: [ObjectIdentifier] = []
        f.strip.onSelect = { selected.append($0) }
        f.strip.onClose = { closed.append($0) }
        f.strip.onNew = { opened += 1 }
        let menu = NSMenu(title: "Tab")
        f.strip.tabMenu = { asked.append($0); return menu }

        let second = try #require(f.strip.tabFrame(f.ids[1]))
        try click(NSPoint(x: second.minX + 20, y: second.midY), in: f)
        try click(center(try #require(f.strip.tabFrame(f.ids[2]))), in: f)
        #expect(selected == [f.ids[1], f.ids[2]])
        #expect(closed.isEmpty && opened == 0)

        try click(center(try #require(f.strip.closeButtonFrame(f.ids[1]))), in: f)
        #expect(closed == [f.ids[1]])
        #expect(selected.count == 2)

        try click(center(f.strip.newButtonFrame), in: f)
        #expect(opened == 1)

        let rightClick = try event(.rightMouseDown, at: center(try #require(f.strip.tabFrame(f.ids[2]))), in: f)
        #expect(f.strip.menu(for: rightClick) === menu)
        #expect(asked == [f.ids[2]])
    }

    /// Dragging a tab in the background never shows it first: only a completed click selects.
    @Test func aTabIsSelectedOnReleaseAndAPressThatBecomesADragSelectsNothing() throws {
        let f = fixture(count: 3, shown: 0)
        var selected: [ObjectIdentifier] = []
        f.strip.onSelect = { selected.append($0) }
        // Without a token there is nothing to drag, so no real drag session starts.
        f.strip.dragToken = { _ in nil }
        let tab = center(try #require(f.strip.tabFrame(f.ids[2])))

        f.strip.mouseDown(with: try event(.leftMouseDown, at: tab, in: f))
        #expect(selected.isEmpty)
        f.strip.mouseDragged(with: try event(.leftMouseDragged, at: NSPoint(x: tab.x + 12, y: tab.y), in: f))
        f.strip.mouseUp(with: try event(.leftMouseUp, at: tab, in: f))
        #expect(selected.isEmpty)

        // A press that moves less than a drag is still a click.
        f.strip.mouseDown(with: try event(.leftMouseDown, at: tab, in: f))
        f.strip.mouseDragged(with: try event(.leftMouseDragged, at: NSPoint(x: tab.x + 2, y: tab.y), in: f))
        #expect(selected.isEmpty)
        f.strip.mouseUp(with: try event(.leftMouseUp, at: tab, in: f))
        #expect(selected == [f.ids[2]])
    }

    @Test func aCloseButtonOfATabThatIsNeitherShownNorHoveredIsNotClickable() throws {
        let f = fixture(count: 2, shown: 0)
        var closed = 0
        f.strip.onClose = { _ in closed += 1 }
        let hiddenClose = try #require(f.strip.closeButtonFrame(f.ids[1]))
        try click(center(hiddenClose), in: f)
        #expect(closed == 0)
    }

    @Test func accessibilityDescribesTabsAndButtons() throws {
        let f = fixture(count: 2, shown: 1)
        #expect(f.strip.accessibilityRole() == .tabGroup)
        let children = try #require(f.strip.accessibilityChildren() as? [NSView])
        let tabs = Array(children.prefix(2))
        #expect(tabs.allSatisfy { $0.accessibilityRole() == .radioButton })
        #expect(tabs.map { $0.accessibilityLabel() } == ["Folder 1", "Folder 2"])
        #expect(tabs.map { ($0.accessibilityValue() as? NSNumber)?.intValue } == [0, 1])
        let close = try #require(tabs[1].accessibilityChildren()?.first as? NSView)
        #expect(close.accessibilityLabel() == String(localized: "Close Tab", comment: "Accessibility and menu: closes a pane's tab"))
        #expect(children.last?.accessibilityLabel() == String(localized: "New Tab"))
    }

    private func resolved(_ color: NSColor, in appearance: NSAppearance) throws -> NSColor {
        var rgb: NSColor?
        appearance.performAsCurrentDrawingAppearance { rgb = color.usingColorSpace(.sRGB) }
        return try #require(rgb)
    }

    private func contrast(_ first: NSColor, _ second: NSColor, in appearance: NSAppearance) throws -> Double {
        func luminance(_ color: NSColor) throws -> Double {
            let rgb = try resolved(color, in: appearance)
            func linear(_ component: CGFloat) -> Double {
                let value = Double(component)
                return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(rgb.redComponent) + 0.7152 * linear(rgb.greenComponent) + 0.0722 * linear(rgb.blueComponent)
        }
        let a = try luminance(first), b = try luminance(second)
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    private func withPalette(_ palette: ColorTheme, _ body: () throws -> Void) rethrows {
        let saved = ThemeStyle.options, highContrast = ThemeStyle.highContrast
        defer { ThemeStyle.apply(saved, windows: [], highContrast: highContrast) }
        ThemeStyle.apply(ColorThemeOptions(palette: palette), windows: [], highContrast: false)
        try body()
    }

    private var palettes: [ColorTheme] { [.system, ColorTheme.allCases[1], ColorTheme.allCases[ColorTheme.allCases.count - 1]] }

    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua]) func titlesAreReadableOnTheStripInEveryPalette(name: NSAppearance.Name) throws {
        let appearance = try #require(NSAppearance(named: name))
        for palette in palettes {
            try withPalette(palette) {
                let f = fixture(count: 2)
                f.strip.appearance = appearance
                f.strip.updateColorTheme()
                let background = try #require(f.strip.layer?.backgroundColor.flatMap(NSColor.init(cgColor:)))
                let labels = descendants(of: f.strip).compactMap { $0 as? NSTextField }
                #expect(labels.count == 2)
                for label in labels {
                    #expect(try contrast(label.textColor ?? .clear, background, in: appearance) >= 4.5,
                            "\(label.stringValue) in \(palette.rawValue), \(name)")
                }
            }
        }
    }

    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua]) func onlyTheShownTabOfTheFocusedStripCarriesTheAccent(name: NSAppearance.Name) throws {
        let appearance = try #require(NSAppearance(named: name))
        for palette in palettes {
            try withPalette(palette) {
                let f = fixture(count: 3, shown: 1, focused: true)
                f.strip.appearance = appearance
                f.strip.updateColorTheme()
                let indicators = descendants(of: f.strip).filter { $0.accessibilityIdentifier() == "tab-indicator" }
                #expect(indicators.map { $0.isHidden } == [true, false, true])
                let shown = try #require(indicators[1].layer?.backgroundColor.flatMap(NSColor.init(cgColor:)))
                let expected = try resolved(ThemeStyle.accent, in: appearance)
                let actual = try resolved(shown, in: appearance)
                #expect(abs(actual.redComponent - expected.redComponent) < 0.01)
                #expect(abs(actual.greenComponent - expected.greenComponent) < 0.01)
                #expect(abs(actual.blueComponent - expected.blueComponent) < 0.01)

                f.strip.show(f.strip.items, shown: f.ids[1], focused: false)
                #expect(indicators.allSatisfy { $0.isHidden })
            }
        }
    }

    @Test func changingThePaletteChangesTheRenderedBackground() throws {
        let saved = ThemeStyle.options, highContrast = ThemeStyle.highContrast
        defer { ThemeStyle.apply(saved, windows: [], highContrast: highContrast) }
        ThemeStyle.apply(ColorThemeOptions(palette: .system), windows: [], highContrast: false)
        let f = fixture(count: 2)
        f.strip.appearance = NSAppearance(named: .aqua)
        f.strip.updateColorTheme()
        func background() throws -> NSColor {
            let bitmap = try #require(f.strip.bitmapImageRepForCachingDisplay(in: f.strip.bounds))
            f.strip.cacheDisplay(in: f.strip.bounds, to: bitmap)
            let scale = CGFloat(bitmap.pixelsWide) / f.strip.bounds.width
            return try #require(bitmap.colorAt(x: Int(3 * scale), y: Int(bitmap.pixelsHigh) - Int(15 * scale))?.usingColorSpace(.sRGB))
        }
        let before = try background()
        let other = try #require(ColorTheme.allCases.dropFirst().first { palette in
            let options = ColorThemeOptions(palette: palette)
            return options.tintsWindow && options.surfaceColor(in: NSAppearance(named: .aqua)!, reduceTransparency: true,
                                                               role: .content) != ColorThemeOptions().surfaceColor(
                                                                in: NSAppearance(named: .aqua)!, reduceTransparency: true, role: .content)
        })
        ThemeStyle.apply(ColorThemeOptions(palette: other), windows: [], highContrast: false)
        ThemeStyle.refresh(f.strip)
        let after = try background()
        #expect(abs(before.redComponent - after.redComponent) + abs(before.greenComponent - after.greenComponent)
                + abs(before.blueComponent - after.blueComponent) > 0.01)
    }

    @Test func insertionPositionFollowsTheTabMidpoints() throws {
        let f = fixture(count: 3)
        let frames = try f.ids.map { try #require(f.strip.tabFrame($0)) }
        #expect(f.strip.position(at: NSPoint(x: frames[0].minX + 2, y: 10)) == 0)
        #expect(f.strip.position(at: NSPoint(x: frames[1].minX + 2, y: 10)) == 1)
        #expect(f.strip.position(at: NSPoint(x: frames[1].maxX - 2, y: 10)) == 2)
        #expect(f.strip.position(at: NSPoint(x: frames[2].maxX + 20, y: 10)) == 3)
    }
}
