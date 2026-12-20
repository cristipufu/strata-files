import AppKit

/// Finder's progress pie. A click lists the files.
final class CloudProgressButton: NSButton {
    var fraction = 0.0 {
        didSet { if fraction != oldValue { needsDisplay = true } }
    }
    var diameter: CGFloat = 14 {
        didSet { if diameter != oldValue { needsDisplay = true } }
    }
    var onClick: ((NSView) -> Void)?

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
        ThemeStyle.panelIcon.withAlphaComponent(isHighlighted ? 0.6 : 1).set()
        let ring = NSBezierPath(ovalIn: NSRect(x: center.x - radius, y: center.y - radius, width: diameter, height: diameter).insetBy(dx: 0.75, dy: 0.75))
        ring.lineWidth = 1.5
        ring.stroke()
        guard fraction > 0 else { return }
        let wedge = NSBezierPath()
        wedge.move(to: center)
        // A whole turn would start and end on the same angle and draw nothing.
        wedge.appendArc(withCenter: center, radius: radius - 1, startAngle: 90, endAngle: 90 - 359.9 * min(fraction, 1), clockwise: true)
        wedge.close()
        wedge.fill()
    }

    override var isFlipped: Bool { false }
}
