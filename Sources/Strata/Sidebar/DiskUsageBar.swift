import AppKit

/// The row provides the same information as text for VoiceOver and the tooltip.
final class DiskUsageBar: NSView {
    static let height: CGFloat = 3

    var fraction: Double = 0 {
        didSet { needsDisplay = true }
    }

    override func isAccessibilityElement() -> Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        let contrast = ThemeStyle.highContrast || effectiveAppearance.isHighContrast
        let track = ThemeStyle.panelLabel.withAlphaComponent(contrast ? 0.22 : 0.15)
        fill(width: bounds.width, with: track)
        guard fraction.isFinite, fraction > 0 else { return }
        fill(width: bounds.width * min(fraction, 1), with: contrast ? ThemeStyle.panelLabel : ThemeStyle.panelIcon)
    }

    private func fill(width: CGFloat, with color: NSColor) {
        guard width > 0, bounds.height > 0 else { return }
        let rect = NSRect(x: bounds.minX, y: bounds.minY, width: width, height: bounds.height)
        let radius = min(rect.width, rect.height) / 2
        color.setFill()
        NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
    }
}
