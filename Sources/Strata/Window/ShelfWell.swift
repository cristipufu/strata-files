import AppKit

/// Shows the Shelf: drop files from anywhere, then drag them all out at once or move or copy them into the current
/// folder.
final class ShelfWell: NSView, NSDraggingSource {
    enum Style {
        /// A big icon with the name and the actions under it.
        case large
        /// One line; its host places `actions`.
        case compact
    }

    let shelf: Shelf
    private let copies: CopyProviders
    var activeWindow: () -> BrowserWindowController? = {
        NSApp.orderedWindows.compactMap({ $0.windowController as? BrowserWindowController }).first
    }
    let iconView = NSImageView()
    let actions = NSStackView()
    private let label = NSTextField(labelWithString: "")
    private let style: Style
    private var highlighted = false { didSet { needsDisplay = true } }

    /// `copies` serve drags while no browser window is in front.
    init(shelf: Shelf, copies: CopyProviders, style: Style) {
        self.shelf = shelf
        self.copies = copies
        self.style = style
        super.init(frame: .zero)
        registerForDraggedTypes(FileDrop.fileTypes)
        iconView.imageScaling = .scaleProportionallyUpOrDown
        label.font = .systemFont(ofSize: 12)
        label.textColor = .secondaryLabelColor
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        actions.setViews([
            Self.button(String(localized: "Copy into Current Folder"), symbol: "plus.square.on.square", target: self, action: #selector(copyHere)),
            Self.button(String(localized: "Move into Current Folder"), symbol: "arrow.right.doc.on.clipboard", target: self, action: #selector(moveHere)),
            Self.button(String(localized: "Clear Shelf"), symbol: "xmark.circle", target: self, action: #selector(clear)),
        ], in: .center)
        for view in [iconView, label] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        switch style {
        case .large: layOutLarge()
        case .compact: layOutCompact()
        }
        actions.isHidden = true
        NotificationCenter.default.addObserver(self, selector: #selector(show), name: .shelfChanged, object: shelf)
        show()
    }

    static func button(_ title: String, symbol: String, target: AnyObject?, action: Selector) -> NSButton {
        let button = NSButton(title: title, image: NSImage(systemSymbolName: symbol, accessibilityDescription: title) ?? NSImage(), target: target, action: action)
        button.bezelStyle = .accessoryBarAction
        button.controlSize = .small
        button.imagePosition = .imageOnly
        button.toolTip = title
        return button
    }

    private func layOutLarge() {
        label.alignment = .center
        actions.spacing = 6
        actions.translatesAutoresizingMaskIntoConstraints = false
        addSubview(actions)
        NSLayoutConstraint.activate([
            iconView.centerXAnchor.constraint(equalTo: centerXAnchor),
            iconView.topAnchor.constraint(equalTo: topAnchor, constant: 14),
            iconView.widthAnchor.constraint(equalToConstant: 76),
            iconView.heightAnchor.constraint(equalToConstant: 76),
            label.topAnchor.constraint(equalTo: iconView.bottomAnchor, constant: 8),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            actions.centerXAnchor.constraint(equalTo: centerXAnchor),
            actions.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
        ])
    }

    private func layOutCompact() {
        actions.spacing = 0
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 44),
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 28),
            iconView.heightAnchor.constraint(equalToConstant: 28),
            label.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 8),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    @objc private func show() {
        let items = shelf.items
        let wasEmpty = actions.isHidden
        actions.isHidden = items.isEmpty
        if items.isEmpty {
            iconView.image = NSImage(systemSymbolName: "tray.and.arrow.down", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: style == .large ? 34 : 16, weight: .light))
            iconView.contentTintColor = .tertiaryLabelColor
            label.stringValue = String(localized: "Drop files here")
        } else {
            // Until they're read, the items' icon shown before, or a document's.
            if let read = items.count == 1 ? shelf.icons[items[0]] : shelf.together {
                iconView.image = read
            } else if wasEmpty {
                iconView.image = NSWorkspace.shared.icon(for: .item)
            }
            iconView.contentTintColor = nil
            label.stringValue = items.count == 1 ? items[0].lastPathComponent
                : String(localized: "\(items.count) items · drag out to drop them all", comment: "plural")
        }
        label.lineBreakMode = items.count == 1 ? .byTruncatingMiddle : .byTruncatingTail
        label.toolTip = label.stringValue
    }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 12, yRadius: 12)
        path.setLineDash([5, 4], count: 2, phase: 0)
        path.lineWidth = 1.5
        (highlighted ? ThemeStyle.accent : NSColor.tertiaryLabelColor).setStroke()
        path.stroke()
        if highlighted {
            ThemeStyle.accent.withAlphaComponent(0.08).setFill()
            path.fill()
        }
    }

    // MARK: Drop in

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        // Every place showing this Shelf already has them.
        guard (sender.draggingSource as? ShelfWell)?.shelf !== shelf else { return [] }
        highlighted = true
        return .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) { highlighted = false }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        highlighted = false
        return acceptDrop(sender.draggingPasteboard)
    }

    func acceptDrop(_ pasteboard: NSPasteboard) -> Bool {
        let copies = activeWindow()?.services.copies ?? self.copies
        let urls = FileDrop.urls(pasteboard, copies: copies)
        shelf.add(urls)
        return !urls.isEmpty
    }

    // MARK: Drag out

    func pasteboardWriters() -> [any NSPasteboardWriting] {
        let copies = activeWindow()?.services.copies ?? self.copies
        return shelf.items.map { ContainerDragItem.writer(for: $0, copies: copies) }
    }

    override func mouseDragged(with event: NSEvent) {
        let items = shelf.items
        guard !items.isEmpty else { return }
        let draggingItems = zip(items.indices, zip(items, pasteboardWriters())).map { index, pair -> NSDraggingItem in
            let item = NSDraggingItem(pasteboardWriter: pair.1)
            let offset = CGFloat(min(index, 4)) * 4
            item.setDraggingFrame(iconView.frame.offsetBy(dx: offset, dy: -offset), contents: shelf.icons[pair.0] ?? iconView.image)
            return item
        }
        beginDraggingSession(with: draggingItems, event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        sourceMask(session.draggingPasteboard)
    }

    func sourceMask(_ pasteboard: NSPasteboard) -> NSDragOperation {
        let copies = activeWindow()?.services.copies ?? self.copies
        return FileDrop.sourceMask([.copy, .move, .generic], pasteboard, copies: copies)
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        // Items that were moved somewhere else leave the shelf.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak shelf] in shelf?.refresh() }
    }

    // MARK: Actions

    func transfer(move: Bool) {
        guard let controller = activeWindow(), case .folder = controller.destination,
              let target = controller.browser.targetDirectory else { return }
        let urls = shelf.items
        // Onto a server: copied there through the server (what's on the Shelf stays).
        if controller.services.remote.copies.contains(target) {
            return controller.browser.serverCommands.copy(urls, into: target, move: false)
        }
        guard !ReadOnlyCopies.contains(target, copies: controller.services.copies), !Trash.isTrash(target) else { return }
        let job = controller.services.transfers.enqueue(urls, to: target, mode: move ? .move : .copy,
                                               undo: controller.window?.undoManager, conflicts: .sheet(for: controller.window))
        job.onFinish = { [weak shelf] job in
            shelf?.remove(move ? Set(job.completedMoves.map { $0.from.lexicallyStandardized }) : [])
        }
    }

    @objc private func copyHere() { transfer(move: false) }
    @objc private func moveHere() { transfer(move: true) }

    @objc private func clear() { shelf.clear() }
}
