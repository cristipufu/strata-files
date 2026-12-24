import AppKit

/// The Shelf at the bottom of a window's sidebar. It collapses to its title, like the sections above it.
final class SidebarShelf: NSView {
    let well: ShelfWell
    let collapseButton: NSButton
    let count = NSTextField(labelWithString: "")
    private let preferences: Prefs
    private let detach: NSButton
    private var focusObservation: NSKeyValueObservation?
    private var isHovered = false { didSet { showControls() } }

    init(services: BrowserServices) {
        preferences = services.preferences
        well = ShelfWell(shelf: services.shelf, copies: services.copies, style: .compact)
        detach = ShelfWell.button(String(localized: "Show Shelf in Floating Window"), symbol: "macwindow.on.rectangle",
                                  target: nil, action: #selector(AppDelegate.showShelfInFloatingWindow(_:)))
        let name = String(localized: "Shelf")
        collapseButton = ShelfWell.button(name, symbol: "chevron.down", target: nil, action: #selector(toggleCollapsed))
        super.init(frame: .zero)
        collapseButton.target = self
        // Another window can be in front while a drag or a click reaches this one.
        well.activeWindow = { [weak self] in self?.window?.windowController as? BrowserWindowController }
        // A drop anywhere here goes to the Shelf, also on its title alone.
        well.unregisterDraggedTypes()
        registerForDraggedTypes(FileDrop.fileTypes)

        let title = NSTextField(labelWithString: name)
        title.font = .systemFont(ofSize: 11, weight: .semibold)
        title.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        title.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(toggleCollapsed)))
        count.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        for label in [title, count] { label.textColor = .secondaryLabelColor }
        layOut(header: NSStackView(views: [title, count, NSView(), well.clearButton, detach, collapseButton]))

        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
        preferences.notifications.addObserver(self, selector: #selector(collapsedChanged), name: .shelfPlacementChanged, object: preferences)
        NotificationCenter.default.addObserver(self, selector: #selector(show), name: .shelfChanged, object: well.shelf)
        show()
    }

    private func layOut(header: NSStackView) {
        header.spacing = 2
        header.setCustomSpacing(5, after: header.views[0])
        for button in [well.clearButton, detach, collapseButton] {
            button.showsBorderOnlyWhileMouseInside = true
            button.contentTintColor = .secondaryLabelColor
            button.widthAnchor.constraint(equalToConstant: 24).isActive = true
        }
        // The stack drops the views it hides, and their space.
        let rows = NSStackView(views: [header, well, well.actions])
        rows.orientation = .vertical
        rows.spacing = 6
        rows.translatesAutoresizingMaskIntoConstraints = false
        addSubview(rows)
        NSLayoutConstraint.activate([
            header.widthAnchor.constraint(equalTo: rows.widthAnchor, constant: -4),
            header.heightAnchor.constraint(equalToConstant: 20),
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

    // MARK: Collapsing

    @objc private func toggleCollapsed() { preferences.sidebarShelfCollapsed.toggle() }

    @objc private func collapsedChanged() {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            context.allowsImplicitAnimation = true
            show()
            window?.layoutIfNeeded()
        }
    }

    @objc private func show() {
        let collapsed = preferences.sidebarShelfCollapsed, items = well.shelf.items
        well.isHidden = collapsed
        well.actions.isHidden = collapsed || items.isEmpty
        well.clearButton.isHidden = collapsed || items.isEmpty
        detach.isHidden = collapsed
        count.stringValue = items.count.formatted()
        count.isHidden = !collapsed || items.isEmpty
        collapseButton.image = NSImage(systemSymbolName: collapsed ? "chevron.right" : "chevron.down", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 10, weight: .semibold))
        collapseButton.setAccessibilityValue(collapsed ? String(localized: "Collapsed") : String(localized: "Expanded"))
        showControls()
    }

    /// Under the pointer, as for the sidebar's sections, or with the keyboard on one of them; the way back stays in
    /// sight while collapsed.
    private func showControls() {
        let inUse = isHovered || [well.clearButton, detach, collapseButton].contains { $0 === window?.firstResponder }
        for button in [well.clearButton, detach] { button.alphaValue = inUse ? 1 : 0 }
        collapseButton.alphaValue = inUse || preferences.sidebarShelfCollapsed ? 1 : 0
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        focusObservation = window?.observe(\.firstResponder) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.showControls() }
        }
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }

    // MARK: Drop in

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard sender.draggingSourceOperationMask.contains(.copy) else { return [] }
        let operation = well.draggingEntered(sender)
        if operation != [] { preferences.sidebarShelfCollapsed = false }
        return operation
    }

    override func draggingExited(_ sender: NSDraggingInfo?) { well.draggingExited(sender) }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool { well.performDragOperation(sender) }
}
