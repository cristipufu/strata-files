import AppKit

final class FileComparisonCell: NSTableCellView {
    static let rowHeight: CGFloat = 18

    private let number = NSTextField(labelWithString: "")
    private let marker = NSTextField(labelWithString: "")
    private let source = NSTextField(labelWithString: "")
    private var changeColor: NSColor?

    override init(frame: NSRect) {
        super.init(frame: frame)
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        number.font = .monospacedDigitSystemFont(ofSize: 10, weight: .regular)
        number.alignment = .right
        marker.font = font
        marker.alignment = .center
        source.font = font
        source.lineBreakMode = .byTruncatingTail
        source.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for field in [number, marker, source] {
            field.usesSingleLineMode = true
            field.translatesAutoresizingMaskIntoConstraints = false
            addSubview(field)
            field.centerYAnchor.constraint(equalTo: centerYAnchor).isActive = true
        }
        textField = source
        NSLayoutConstraint.activate([
            number.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            number.widthAnchor.constraint(equalToConstant: 34),
            marker.leadingAnchor.constraint(equalTo: number.trailingAnchor, constant: 2),
            marker.widthAnchor.constraint(equalToConstant: 14),
            source.leadingAnchor.constraint(equalTo: marker.trailingAnchor, constant: 2),
            source.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    func show(_ pair: LineDiff.Columns.Pair, isLeft: Bool) {
        let line = isLeft ? pair.left : pair.right
        let lineNumber = isLeft ? line?.oldNumber : line?.newNumber
        number.stringValue = lineNumber.map(String.init) ?? ""
        (marker.stringValue, changeColor) = switch line?.kind {
        case .added: ("+", .systemGreen)
        case .removed: ("−", .systemRed)
        case .same, nil: ("", nil)
        }
        if let count = pair.gap {
            source.stringValue = String(localized: "\(count) unchanged lines", comment: "plural")
        } else {
            source.stringValue = line?.text ?? ""
        }
        updateColors()
    }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { updateColors() }
    }

    private func updateColors() {
        let selected = backgroundStyle == .emphasized
        number.textColor = selected ? .alternateSelectedControlTextColor : .secondaryLabelColor
        marker.textColor = selected ? .alternateSelectedControlTextColor : changeColor
        source.textColor = selected ? .alternateSelectedControlTextColor : .labelColor
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        if backgroundStyle != .emphasized, let changeColor {
            changeColor.withAlphaComponent(0.10).setFill()
            dirtyRect.intersection(bounds).fill()
        }
        super.draw(dirtyRect)
    }
}
