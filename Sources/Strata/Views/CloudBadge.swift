import AppKit

/// An item's iCloud (or File Provider) state: a cloud with a down arrow for items only in the cloud, an up arrow for
/// items only here, and no arrow for items in both places.
final class CloudBadge: NSImageView, ColorThemeUpdating {
    var status: CloudStatus? {
        didSet {
            guard status != oldValue else { return }
            let shown = status.flatMap { $0.symbolName == nil ? nil : $0 }
            image = shown?.symbolName.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: shown?.label) }
            isHidden = shown == nil
            toolTip = shown?.label
            setAccessibilityElement(shown != nil)
            setAccessibilityLabel(shown?.label)
            invalidateIntrinsicContentSize()
        }
    }

    /// Set from the cell's, so the badge turns white on a selected row.
    var backgroundStyle: NSView.BackgroundStyle = .normal {
        didSet { updateColorTheme() }
    }

    func updateColorTheme() {
        contentTintColor = backgroundStyle == .emphasized ? ThemeStyle.selectedText : .secondaryLabelColor
    }

    /// Over an icon (Icons view) the badge sits on a small plate in the window's background color, so it reads on any
    /// image (like the git badge).
    var drawsBacking = false {
        didSet { needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        if drawsBacking, image != nil {
            NSColor.controlBackgroundColor.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 6, yRadius: 6).fill()
        }
        super.draw(dirtyRect)
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        isHidden = true
        imageScaling = .scaleProportionallyDown
        symbolConfiguration = .init(pointSize: 12, weight: .regular)
        contentTintColor = .secondaryLabelColor
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Clicks and drags go to the row or icon underneath (an image view would otherwise take them).
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    static let visibleWidth: CGFloat = 18

    override var intrinsicContentSize: NSSize {
        isHidden ? NSSize(width: 0, height: 14) : NSSize(width: Self.visibleWidth, height: 14)
    }
}

/// The list's iCloud Status column.
final class CloudStatusCellView: NSTableCellView, ColorThemeUpdating {
    let badge = CloudBadge()

    init() {
        super.init(frame: .zero)
        badge.translatesAutoresizingMaskIntoConstraints = false
        addSubview(badge)
        NSLayoutConstraint.activate([badge.centerXAnchor.constraint(equalTo: centerXAnchor), badge.centerYAnchor.constraint(equalTo: centerYAnchor)])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { badge.backgroundStyle = backgroundStyle }
    }

    func updateColorTheme() { badge.updateColorTheme() }
}
