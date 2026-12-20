import AppKit

nonisolated enum DiskFillLevel: Equatable {
    case normal, warning, critical

    static let warningThreshold = 0.8
    static let criticalThreshold = 0.9

    init(fraction: Double) {
        self = if fraction >= Self.criticalThreshold { .critical }
            else if fraction >= Self.warningThreshold { .warning }
            else { .normal }
    }

    var color: NSColor {
        switch self {
        case .normal: .systemBlue
        case .warning: .systemYellow
        case .critical: .systemRed
        }
    }
}

nonisolated extension VolumeSpace {
    var usedFraction: Double? {
        guard let total, total > 0 else { return nil }
        return min(max(Double(total - free) / Double(total), 0), 1)
    }
}

/// The row's tooltip already says how much is free, so VoiceOver skips the bar.
final class DiskUsageBar: NSView {
    static let height: CGFloat = 3

    var fraction: Double = 0 {
        didSet { needsDisplay = true }
    }

    override func isAccessibilityElement() -> Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        fill(width: bounds.width, with: .labelColor.withAlphaComponent(0.15))
        fill(width: max(1, bounds.width * fraction), with: DiskFillLevel(fraction: fraction).color)
    }

    private func fill(width: CGFloat, with color: NSColor) {
        let rect = NSRect(x: bounds.minX, y: bounds.minY, width: width, height: bounds.height)
        let radius = min(rect.width, rect.height) / 2
        color.setFill()
        NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
    }
}
