import AppKit
import Testing
@testable import Strata
@testable import StrataFiles
@testable import StrataModel

/// Hidden, ignored and cut items are drawn dimmed, and stay readable when the Mac changes between light and dark.
@MainActor struct DimmedTextTests {
    private static let light = NSAppearance(named: .aqua)!, dark = NSAppearance(named: .darkAqua)!

    private func brightness(_ color: NSColor?, in appearance: NSAppearance) -> CGFloat? {
        var result: CGFloat?
        appearance.performAsCurrentDrawingAppearance { result = color?.usingColorSpace(.deviceRGB)?.brightnessComponent }
        return result
    }

    private func alpha(_ color: NSColor?, in appearance: NSAppearance) -> CGFloat? {
        var result: CGFloat?
        appearance.performAsCurrentDrawingAppearance { result = color?.usingColorSpace(.deviceRGB)?.alphaComponent }
        return result
    }

    @Test func aDimmedColorKeepsFollowingTheAppearanceItWasMadeIn() {
        let dimmed = NSColor.labelColor.following(alpha: 0.5)
        #expect(brightness(dimmed, in: Self.light) == 0 && brightness(dimmed, in: Self.dark) == 1)
        #expect(alpha(dimmed, in: Self.light) == 0.5 && alpha(dimmed, in: Self.dark) == 0.5)
        // What was wrong: the system color at half strength is fixed to the appearance in effect when it was made.
        var fixed = NSColor.labelColor
        Self.light.performAsCurrentDrawingAppearance { fixed = NSColor.labelColor.withAlphaComponent(0.5) }
        #expect(brightness(fixed, in: Self.dark) == 0)
    }

    @Test func hiddenRowsInTheListTurnLightWithTheMacInsteadOfStayingBlack() async throws {
        let tree = try TestTree("home/.hidden.txt", "home/visible.txt")
        let environment = try IndependentEnvironment()
        environment.preferences.showHidden = true
        let window = BrowserWindowController(location: tree.url("home"), services: environment.services)
        window.window?.appearance = Self.light
        defer { window.close(); withExtendedLifetime(environment) {} }
        let browser = window.browser
        await browser.directoryReads.task?.value
        let outline = browser.outlineView
        outline.layoutSubtreeIfNeeded()
        let hidden = try #require((0..<outline.numberOfRows).first { (outline.item(atRow: $0) as? FileNode)?.entry.name == ".hidden.txt" })
        let visible = try #require((0..<outline.numberOfRows).first { (outline.item(atRow: $0) as? FileNode)?.entry.name == "visible.txt" })

        // Rows set up while the Mac was light, then it goes dark: the rows are not set up again.
        window.window?.appearance = Self.dark
        outline.layoutSubtreeIfNeeded()
        for column in 0..<outline.numberOfColumns {
            for row in [hidden, visible] {
                guard let cell = outline.view(atColumn: column, row: row, makeIfNecessary: false) else { continue }
                for field in cell.subviews.compactMap({ $0 as? NSTextField }) {
                    let attributed = field.attributedStringValue
                    let color = attributed.length > 0 ? attributed.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor : field.textColor
                    #expect(brightness(color, in: Self.dark) == 1, "column \(column) row \(row)")
                    #expect(brightness(color, in: Self.light) == 0, "column \(column) row \(row)")
                    if row == hidden { #expect(alpha(color, in: Self.dark)! <= 0.5, "column \(column)") }
                }
            }
        }
        #expect(tree.snapshot() == ["home/", "home/.hidden.txt", "home/visible.txt"])
    }
}
