import AppKit

/// One tab owns the actions, even when its controls move between the toolbar and the pane header.
class PaneAccessory: NSSplitViewItemAccessoryViewController {
    enum Placement { case toolbar, header }

    /// Compress secondary content first. Keep a usable action before allowing the stack to clip.
    enum FittingPriority {
        static let secondary = NSLayoutConstraint.Priority(110)
        static let action = NSLayoutConstraint.Priority(120)
        static let minimumWidth = NSLayoutConstraint.Priority(140)
        static let clipping = NSLayoutConstraint.Priority(150)
    }

    let placement: Placement

    init(placement: Placement = .toolbar) {
        self.placement = placement
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { return nil }

    func content(holding stack: NSStackView) -> NSView {
        // A stack's preferred width must yield to the split view before the pane gets its new width to lay out.
        stack.setClippingResistancePriority(FittingPriority.clipping, for: .horizontal)
        guard placement == .header else { return ThemeAccessoryView.bar(holding: stack) }
        let container = NSView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)
        NSLayoutConstraint.activate(stack.fillingConstraints(in: container))
        return container
    }

    func preferMinimumWidth(_ width: CGFloat, for control: NSControl) {
        let minimum = control.widthAnchor.constraint(greaterThanOrEqualToConstant: width)
        minimum.priority = FittingPriority.minimumWidth
        minimum.isActive = true
    }

    func fitHeader(width: CGFloat) {}
}

/// Shares a line with a path, title or tab strip. Leave room for the name and the new-tab button.
final class PaneHeaderControls: NSView {
    private static let leadingSpace = PaneTabStrip.minimumWidth
    private static let trailingInset: CGFloat = 12
    private static let spacing: CGFloat = 4
    private lazy var collapsed = widthAnchor.constraint(equalToConstant: 0)
    private(set) var accessory: PaneAccessory?

    func attach(to parent: NSView, centeredOn center: NSLayoutYAxisAnchor) {
        translatesAutoresizingMaskIntoConstraints = false
        parent.addSubview(self)
        let limit = widthAnchor.constraint(lessThanOrEqualTo: parent.widthAnchor, constant: -Self.leadingSpace)
        limit.priority = .init(900)
        NSLayoutConstraint.activate([
            trailingAnchor.constraint(equalTo: parent.trailingAnchor),
            centerYAnchor.constraint(equalTo: center),
            heightAnchor.constraint(equalToConstant: PaneTabStrip.height - 2),
            collapsed, limit,
        ])
    }

    func show(_ next: PaneAccessory?) {
        guard accessory !== next else { return }
        accessory?.view.removeFromSuperview()
        accessory = next
        collapsed.isActive = next == nil
        guard let next else { return }
        let content = next.view
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.spacing),
            content.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.trailingInset),
            content.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    func fit(in width: CGFloat, reserving preferredSpace: CGFloat = 0) {
        let leading = max(Self.leadingSpace, preferredSpace)
        accessory?.fitHeader(width: max(0, width - leading - Self.spacing - Self.trailingInset))
    }
}

extension ThemeAccessoryView {
    /// A bar of controls above a pane's files (a notice, the search's scope): `stack` with the bar's insets, filling
    /// a bar 34 points tall.
    static func bar(holding stack: NSStackView) -> ThemeAccessoryView {
        stack.edgeInsets = NSEdgeInsets(top: 6, left: 14, bottom: 6, right: 14)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let container = ThemeAccessoryView()
        container.addSubview(stack)
        NSLayoutConstraint.activate(stack.fillingConstraints(in: container) + [container.heightAnchor.constraint(equalToConstant: 34)])
        return container
    }
}
