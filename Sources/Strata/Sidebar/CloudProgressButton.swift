import AppKit

/// Finder's progress pie. A click lists the files.
final class CloudProgressButton: NSButton {
    var fraction = 0.0 {
        didSet { if fraction != oldValue { needsDisplay = true } }
    }
    var diameter: CGFloat = 16 {
        didSet { if diameter != oldValue { needsDisplay = true } }
    }
    var onClick: ((NSView) -> Void)?
    /// As faint as Finder's.
    private static let strength: CGFloat = 0.46

    override init(frame: NSRect) {
        super.init(frame: frame)
        title = ""
        isBordered = false
        refusesFirstResponder = true
        target = self
        action = #selector(clicked)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { return nil }

    @objc private func clicked() { onClick?(self) }

    override func draw(_ dirtyRect: NSRect) {
        let center = NSPoint(x: bounds.midX, y: bounds.midY), radius = diameter / 2
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        // Drawn solid and faded as one: the ring and the pie overlap, and would show a brighter edge there.
        context.setAlpha(isHighlighted ? 0.8 : effectiveAppearance.isHighContrast ? 1 : Self.strength)
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        defer { context.endTransparencyLayer() }
        ThemeStyle.panelIcon.withAlphaComponent(1).set()
        let ring = NSBezierPath(ovalIn: NSRect(x: center.x - radius, y: center.y - radius, width: diameter, height: diameter).insetBy(dx: 0.5, dy: 0.5))
        ring.stroke()
        guard fraction > 0 else { return }
        let wedge = NSBezierPath()
        wedge.move(to: center)
        // A whole turn would start and end on the same angle and draw nothing.
        wedge.appendArc(withCenter: center, radius: radius - 0.5, startAngle: 90, endAngle: 90 - 359.9 * min(fraction, 1), clockwise: true)
        wedge.close()
        wedge.fill()
    }

    override var isFlipped: Bool { false }
}
