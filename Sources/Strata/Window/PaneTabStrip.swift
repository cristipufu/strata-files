import AppKit

struct PaneTabItem: Equatable {
    let id: ObjectIdentifier
    var title: String
    var symbol: String
}

/// The tabs of one side of a window. It decides nothing: clicks and menus go out through the callbacks.
final class PaneTabStrip: NSView, ColorThemeUpdating, NSDraggingSource {
    static let height: CGFloat = 30
    static let minimumTabWidth: CGFloat = 96
    private static let newButtonWidth: CGFloat = 30
    static let minimumWidth = minimumTabWidth + newButtonWidth

    var preferredWidth: CGFloat { CGFloat(items.count) * Self.minimumTabWidth + Self.newButtonWidth }

    var onSelect: ((ObjectIdentifier) -> Void)?
    var onClose: ((ObjectIdentifier) -> Void)?
    var onNew: (() -> Void)?
    var tabMenu: ((ObjectIdentifier) -> NSMenu?)?
    /// The window mints the token that names the tab being dragged.
    var dragToken: ((ObjectIdentifier) -> String?)?
    var onDrop: ((_ token: String, _ position: Int) -> Bool)?
    var fileDrop: ((ObjectIdentifier, NSDraggingInfo) -> PaneTabFileDrop?)?
    var onFileHover: ((ObjectIdentifier, Int) -> Void)?
    var onFileDragEnd: ((Int) -> Void)?
    var fileDrag = SpringLoader.Hover()
    private(set) var items: [PaneTabItem] = []

    private struct FileHover {
        let tab: ObjectIdentifier
        let folder: FilePathKey
        let revision: Int

        func matches(_ id: ObjectIdentifier, _ drop: PaneTabFileDrop) -> Bool {
            tab == id && revision == drop.revision && folder == drop.folder.fileViewKey
        }
    }

    private var fileHover: FileHover?
    private var shown: ObjectIdentifier?
    private var focused = false
    private var hovered: ObjectIdentifier?
    private var pressed: Target?
    private var pressedAt: NSPoint = .zero
    private static let dragThreshold: CGFloat = 4
    private var tabs: [ObjectIdentifier: PaneTabView] = [:]
    private let scrollView = NSScrollView()
    private let row = NSView()
    private let newButton = NSButton()
    private let border = NSView()

    private enum Target: Equatable {
        case tab(ObjectIdentifier)
        case close(ObjectIdentifier)
        case new
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        scrollView.hasHorizontalScroller = false
        scrollView.hasVerticalScroller = false
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.documentView = row
        newButton.isBordered = false
        newButton.imagePosition = .imageOnly
        newButton.image = NSImage(systemSymbolName: "plus", accessibilityDescription: nil)
        newButton.symbolConfiguration = .init(pointSize: 11, weight: .semibold)
        newButton.contentTintColor = .secondaryLabelColor
        newButton.target = self
        newButton.action = #selector(newPressed)
        newButton.setAccessibilityLabel(String(localized: "New Tab"))
        border.wantsLayer = true
        for view in [scrollView, newButton, border] { addSubview(view) }
        setAccessibilityElement(true)
        setAccessibilityRole(.tabGroup)
        registerForDraggedTypes([.paneTab] + FileDrop.types)
        updateColorTheme()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: Self.height) }

    func show(_ items: [PaneTabItem], shown: ObjectIdentifier, focused: Bool) {
        let revealSelection = self.shown != shown
        guard revealSelection || self.focused != focused || self.items != items else { return }
        if self.items.map(\.id) != items.map(\.id) { clearFileHover() }
        self.items = items
        self.shown = shown
        self.focused = focused
        let ids = Set(items.map(\.id))
        for (id, tab) in tabs where !ids.contains(id) {
            tab.removeFromSuperview()
            tabs[id] = nil
        }
        if let hovered, !ids.contains(hovered) { self.hovered = nil }
        for item in items where tabs[item.id] == nil {
            let tab = PaneTabView()
            let id = item.id
            tab.onSelect = { [weak self] in self?.onSelect?(id) }
            tab.onClose = { [weak self] in self?.onClose?(id) }
            tabs[item.id] = tab
            row.addSubview(tab)
        }
        for item in items {
            tabs[item.id]?.configure(item, shown: item.id == shown, focused: focused,
                                     closable: items.count > 1, revealsClose: item.id == shown || item.id == hovered)
        }
        needsLayout = true
        layoutSubtreeIfNeeded()
        if revealSelection, let tab = tabs[shown] { row.scrollToVisible(tab.frame) }
    }

    func tabFrame(_ id: ObjectIdentifier) -> NSRect? {
        tabs[id].map { row.convert($0.frame, to: self) }
    }

    func closeButtonFrame(_ id: ObjectIdentifier) -> NSRect? {
        guard let tab = tabs[id], let frame = tab.closeFrame else { return nil }
        return tab.convert(frame, to: self)
    }

    var newButtonFrame: NSRect { newButton.frame }

    /// The index a tab dropped at `point` (in the strip's coordinates) would take.
    func position(at point: NSPoint) -> Int {
        guard !items.isEmpty else { return 0 }
        let width = tabWidth
        let x = row.convert(point, from: self).x
        return min(max(Int(((x + width / 2) / width).rounded(.down)), 0), items.count)
    }

    private var visibleWidth: CGFloat { max(0, bounds.width - Self.newButtonWidth) }

    private var tabWidth: CGFloat {
        items.isEmpty ? 0 : max(Self.minimumTabWidth, visibleWidth / CGFloat(items.count))
    }

    override func layout() {
        super.layout()
        // Search controls can narrow the strip without changing tabs. Respect a manual scroll away from this tab.
        let selected = shown.flatMap { tabs[$0] }
        let keepVisible = visibleWidth < scrollView.frame.width && selected.map { row.visibleRect.intersects($0.frame) } == true
        scrollView.frame = NSRect(x: 0, y: 0, width: visibleWidth, height: bounds.height)
        let width = tabWidth
        row.setFrameSize(NSSize(width: max(visibleWidth, width * CGFloat(items.count)), height: bounds.height))
        for (index, item) in items.enumerated() {
            tabs[item.id]?.frame = NSRect(x: width * CGFloat(index), y: 0, width: width, height: bounds.height)
        }
        if keepVisible, let selected { row.scrollToVisible(selected.frame) }
        newButton.frame = NSRect(x: visibleWidth, y: 0, width: Self.newButtonWidth, height: bounds.height)
        border.frame = NSRect(x: 0, y: 0, width: bounds.width, height: 1)
    }

    private func target(at point: NSPoint) -> Target? {
        if newButton.frame.contains(point) { return .new }
        guard point.x < visibleWidth, let item = items.first(where: { tabFrame($0.id)?.contains(point) == true }) else {
            return nil
        }
        if let close = closeButtonFrame(item.id), tabs[item.id]?.closeIsRevealed == true, close.contains(point) {
            return .close(item.id)
        }
        return .tab(item.id)
    }

    // The strip takes every click itself, so a tab drag can start from anywhere in it (and the buttons stay for
    // accessibility).
    override func hitTest(_ point: NSPoint) -> NSView? {
        bounds.contains(convert(point, from: superview)) ? self : nil
    }

    override func mouseDown(with event: NSEvent) {
        pressedAt = convert(event.locationInWindow, from: nil)
        pressed = target(at: pressedAt)
    }

    // A press that becomes a drag is no click: dragging a tab in the background leaves the one on show alone.
    override func mouseDragged(with event: NSEvent) {
        guard case .tab(let id) = pressed else { return }
        let point = convert(event.locationInWindow, from: nil)
        guard hypot(point.x - pressedAt.x, point.y - pressedAt.y) > Self.dragThreshold else { return }
        pressed = nil
        guard let item = dragItem(for: id), let frame = tabFrame(id) else { return }
        let dragging = NSDraggingItem(pasteboardWriter: item)
        dragging.setDraggingFrame(frame, contents: tabs[id].map(snapshot))
        beginDraggingSession(with: [dragging], event: event, source: self)
    }

    /// What a drag of the tab puts on the pasteboard: only the window's token for it.
    func dragItem(for id: ObjectIdentifier) -> NSPasteboardItem? {
        guard let token = dragToken?(id) else { return nil }
        let item = NSPasteboardItem()
        item.setString(token, forType: .paneTab)
        return item
    }

    private func snapshot(of tab: NSView) -> NSImage {
        let image = NSImage(size: tab.bounds.size)
        if let rep = tab.bitmapImageRepForCachingDisplay(in: tab.bounds) {
            tab.cacheDisplay(in: tab.bounds, to: rep)
            image.addRepresentation(rep)
        }
        return image
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? .move : []
    }

    // AppKit sends updates even for a still pointer during drag tracking. No timer can fire after an exit.
    override func wantsPeriodicDraggingUpdates() -> Bool { true }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        clearFileHover()
        fileDrag.begin(sender)
        return draggingUpdated(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard fileDrag.owns(sender) else { return [] }
        if sender.draggingPasteboard.types?.contains(.paneTab) == true {
            clearFileHover()
            return .move
        }
        guard let (id, drop) = fileTarget(sender), fileDrag.owns(sender) else {
            if fileDrag.owns(sender) { clearFileHover() }
            return []
        }
        if fileHover?.matches(id, drop) != true {
            clearFileHover()
            fileDrag.begin(sender)
            if id != shown { fileDrag.schedule() }
            fileHover = FileHover(tab: id, folder: drop.folder.fileViewKey, revision: drop.revision)
        }
        tabs[id]?.highlightDrop(!drop.operation.isEmpty)
        if fileDrag.takeOpening() {
            if id != shown { onFileHover?(id, sender.draggingSequenceNumber) }
        }
        return drop.operation
    }

    private func fileTarget(_ sender: NSDraggingInfo) -> (ObjectIdentifier, PaneTabFileDrop)? {
        let point = convert(sender.draggingLocation, from: nil)
        guard !isHiddenOrHasHiddenAncestor, bounds.contains(point) else { return nil }
        switch target(at: point) {
        case .tab(let id), .close(let id):
            guard let drop = fileDrop?(id, sender) else { return nil }
            return (id, drop)
        case .new, nil: return nil
        }
    }

    private func clearFileHover() {
        if let fileHover { tabs[fileHover.tab]?.highlightDrop(false) }
        fileHover = nil
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        if let sender, !fileDrag.owns(sender) { return }
        fileDrag.end()
        clearFileHover()
    }

    // Exiting the strip for the file list is still part of the same drag.
    override func draggingEnded(_ sender: NSDraggingInfo) {
        DragFacts.end(sender)
        draggingExited(sender)
        onFileDragEnd?(sender.draggingSequenceNumber)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        defer { draggingExited(sender) }
        if sender.draggingPasteboard.types?.contains(.paneTab) == true {
            guard let token = sender.draggingPasteboard.string(forType: .paneTab) else { return false }
            return onDrop?(token, position(at: convert(sender.draggingLocation, from: nil))) ?? false
        }
        guard fileDrag.owns(sender), let (id, drop) = fileTarget(sender),
              fileDrag.owns(sender), fileHover?.matches(id, drop) == true else { return false }
        return drop.accept(sender)
    }

    override func mouseUp(with event: NSEvent) {
        defer { pressed = nil }
        guard let pressed, pressed == target(at: convert(event.locationInWindow, from: nil)) else { return }
        switch pressed {
        case .close(let id): onClose?(id)
        case .new: onNew?()
        case .tab(let id): onSelect?(id)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        switch target(at: convert(event.locationInWindow, from: nil)) {
        case .tab(let id), .close(let id): tabMenu?(id)
        default: nil
        }
    }

    override func scrollWheel(with event: NSEvent) {
        scrollView.scrollWheel(with: event)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self))
    }

    override func mouseMoved(with event: NSEvent) {
        var id: ObjectIdentifier?
        switch target(at: convert(event.locationInWindow, from: nil)) {
        case .tab(let tab), .close(let tab): id = tab
        default: break
        }
        setHovered(id)
    }

    override func mouseExited(with event: NSEvent) { setHovered(nil) }

    private func setHovered(_ id: ObjectIdentifier?) {
        guard id != hovered else { return }
        hovered = id
        for item in items { tabs[item.id]?.reveal(item.id == shown || item.id == hovered) }
    }

    @objc private func newPressed() { onNew?() }

    override func accessibilityChildren() -> [Any]? {
        items.compactMap { tabs[$0.id] } + [newButton]
    }

    func updateColorTheme() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = ThemeStyle.surface(.content).cgColor
            border.layer?.backgroundColor = ThemeStyle.border.cgColor
        }
        for tab in tabs.values { tab.updateColorTheme() }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColorTheme()
    }
}

private final class PaneTabView: NSView, ColorThemeUpdating {
    var onSelect: (() -> Void)?
    var onClose: (() -> Void)?
    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private let closeButton = NSButton()
    private let indicator = NSView()
    private var isShown = false
    private var isFocused = false
    private var isClosable = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        icon.symbolConfiguration = .init(pointSize: 11, weight: .semibold)
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.lineBreakMode = .byTruncatingMiddle
        closeButton.isBordered = false
        closeButton.imagePosition = .imageOnly
        closeButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: nil)
        closeButton.symbolConfiguration = .init(pointSize: 9, weight: .bold)
        closeButton.contentTintColor = .secondaryLabelColor
        closeButton.target = self
        closeButton.action = #selector(closePressed)
        closeButton.setAccessibilityLabel(String(localized: "Close Tab", comment: "Accessibility and menu: closes a pane's tab"))
        indicator.wantsLayer = true
        indicator.setAccessibilityIdentifier("tab-indicator")
        for view in [icon, label, closeButton, indicator] { addSubview(view) }
        setAccessibilityElement(true)
        setAccessibilityRole(.radioButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private static let closeSide: CGFloat = 16

    var closeFrame: NSRect? {
        isClosable ? NSRect(x: bounds.width - Self.closeSide - 6, y: (bounds.height - Self.closeSide) / 2,
                            width: Self.closeSide, height: Self.closeSide) : nil
    }

    var closeIsRevealed: Bool { isClosable && closeButton.alphaValue > 0 }

    func configure(_ item: PaneTabItem, shown: Bool, focused: Bool, closable: Bool, revealsClose: Bool) {
        isShown = shown
        isFocused = focused
        isClosable = closable
        label.stringValue = item.title
        icon.image = NSImage(systemSymbolName: item.symbol, accessibilityDescription: nil)
        closeButton.isHidden = !closable
        reveal(revealsClose)
        setAccessibilityLabel(item.title)
        setAccessibilityValue(shown ? 1 : 0)
        indicator.isHidden = !(shown && focused)
        needsLayout = true
        updateColorTheme()
    }

    func highlightDrop(_ highlighted: Bool) {
        layer?.borderWidth = highlighted ? 2 : 0
    }

    func reveal(_ revealed: Bool) {
        closeButton.alphaValue = revealed ? 1 : 0
    }

    override func layout() {
        super.layout()
        icon.frame = NSRect(x: 10, y: (bounds.height - 14) / 2, width: 14, height: 14)
        let trailing = closeFrame?.minX ?? bounds.width - 10
        let height = label.intrinsicContentSize.height
        label.frame = NSRect(x: icon.frame.maxX + 6, y: (bounds.height - height) / 2,
                             width: max(0, trailing - icon.frame.maxX - 10), height: height)
        closeButton.frame = closeFrame ?? .zero
        indicator.frame = NSRect(x: 0, y: 0, width: bounds.width, height: 2)
    }

    override func accessibilityChildren() -> [Any]? { closeButton.isHidden ? [] : [closeButton] }

    override func accessibilityPerformPress() -> Bool {
        onSelect?()
        return true
    }

    @objc private func closePressed() { onClose?() }

    func updateColorTheme() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = nil
            if isShown { layer?.backgroundColor = ThemeStyle.iconSelection.cgColor }
            layer?.borderColor = ThemeStyle.accent.cgColor
            indicator.layer?.backgroundColor = ThemeStyle.accent.cgColor
        }
        label.textColor = isShown ? .labelColor : .secondaryLabelColor
        icon.contentTintColor = isShown && isFocused ? ThemeStyle.accent : .tertiaryLabelColor
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColorTheme()
    }
}
