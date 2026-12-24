import AppKit

/// The Shelf at the bottom of a window's sidebar.
final class SidebarShelf: NSView {
    let well: ShelfWell

    init(services: BrowserServices) {
        well = ShelfWell(shelf: services.shelf, copies: services.copies, style: .compact)
        super.init(frame: .zero)
        // Another window can be in front while a drag or a click reaches this one.
        well.activeWindow = { [weak self] in self?.window?.windowController as? BrowserWindowController }

        let title = NSTextField(labelWithString: String(localized: "Shelf"))
        title.font = .systemFont(ofSize: 11, weight: .semibold)
        title.textColor = .secondaryLabelColor
        title.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let detach = ShelfWell.button(String(localized: "Show Shelf in Floating Window"), symbol: "macwindow.on.rectangle",
                                      target: nil, action: #selector(AppDelegate.showShelfInFloatingWindow(_:)))
        let header = NSStackView(views: [title, NSView(), well.clearButton, detach])
        header.spacing = 2
        for button in [well.clearButton, detach] {
            button.showsBorderOnlyWhileMouseInside = true
            button.contentTintColor = .secondaryLabelColor
            button.widthAnchor.constraint(equalToConstant: 24).isActive = true
        }
        // The stack drops the row of actions, and its space, while the Shelf is empty.
        let rows = NSStackView(views: [header, well, well.actions])
        rows.orientation = .vertical
        rows.spacing = 6
        rows.translatesAutoresizingMaskIntoConstraints = false
        addSubview(rows)
        NSLayoutConstraint.activate([
            header.widthAnchor.constraint(equalTo: rows.widthAnchor, constant: -4),
            well.widthAnchor.constraint(equalTo: rows.widthAnchor),
            well.actions.widthAnchor.constraint(equalTo: rows.widthAnchor),
            rows.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            rows.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            rows.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            rows.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}
