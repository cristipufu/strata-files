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
        for view in [title, well.actions, detach, well] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        // Narrow enough to leave room for the title in the narrowest sidebar.
        NSLayoutConstraint.activate((well.actions.views + [detach]).map { $0.widthAnchor.constraint(equalToConstant: 24) })
        NSLayoutConstraint.activate([
            title.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            title.centerYAnchor.constraint(equalTo: detach.centerYAnchor),
            well.actions.leadingAnchor.constraint(greaterThanOrEqualTo: title.trailingAnchor, constant: 4),
            well.actions.trailingAnchor.constraint(equalTo: detach.leadingAnchor),
            well.actions.centerYAnchor.constraint(equalTo: detach.centerYAnchor),
            detach.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            detach.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            well.topAnchor.constraint(equalTo: detach.bottomAnchor, constant: 4),
            well.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            well.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            well.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }
}
