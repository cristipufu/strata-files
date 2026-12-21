import AppKit

/// The full notice stays available when the pane header only shows its short form.
final class NoticeBar: PaneAccessory {
    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private let button = NSButton()
    private var action: (() -> Void)?

    override func loadView() {
        icon.symbolConfiguration = .init(pointSize: 12, weight: .medium)
        icon.contentTintColor = .secondaryLabelColor
        label.font = placement == .header ? .systemFont(ofSize: 11, weight: .medium) : .systemFont(ofSize: 12)
        label.textColor = .secondaryLabelColor
        label.lineBreakMode = .byTruncatingTail
        button.bezelStyle = .accessoryBarAction
        button.controlSize = .small
        button.cell?.lineBreakMode = .byTruncatingMiddle
        button.target = self
        button.action = #selector(buttonClicked)

        let stack = NSStackView(views: [icon, label, button])
        stack.spacing = 8
        if placement == .toolbar {
            label.setContentHuggingPriority(.init(1), for: .horizontal)
        }
        // Truncate the message first, then a long disk name on the button, before the stack clips either.
        label.setContentCompressionResistancePriority(FittingPriority.secondary, for: .horizontal)
        button.setContentCompressionResistancePriority(FittingPriority.action, for: .horizontal)
        preferMinimumWidth(44, for: label)
        view = content(holding: stack)
    }

    func show(symbol: String, text: String, compact: String? = nil, button title: String? = nil, action: (() -> Void)? = nil) {
        loadViewIfNeeded()
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        let short = placement == .header ? compact : nil
        icon.isHidden = short != nil
        label.stringValue = short ?? text
        label.toolTip = text
        label.setAccessibilityLabel(text)
        button.title = title ?? ""
        button.toolTip = title
        button.isHidden = title == nil
        self.action = action
        isHidden = false
    }

    func hide() {
        isHidden = true
        action = nil
    }

    @objc private func buttonClicked() {
        action?()
    }
}
