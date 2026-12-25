import AppKit

extension BrowserWindowController {
    func previewTab(_ tab: Pane, drag: Int) {
        if let previous = tabFileDrag, previous.sequence != drag {
            endTabPreview(drag: previous.sequence)
            guard tabFileDrag == nil else { return }
        }
        guard canChangeTabs, side(of: tab) != nil else { return }
        let previous = tabFileDrag
        let session = TabFileDrag(sequence: drag, window: self, continuing: previous)
        let revision = tab.browser.navigationRevision
        tabFileDrag = session
        // Hiding the previous tab and focusing the next can both call back into the window.
        previous?.dismiss()
        guard tabFileDrag === session, focusTab(tab), tabFileDrag === session, pane === tab, isOnShow(tab),
              canChangeTabs, tab.browser.navigationRevision == revision else {
            if tabFileDrag === session { endTabPreview(drag: drag) }
            return
        }
        session.show(tab)
    }

    func endTabPreview(drag: Int) {
        guard let session = tabFileDrag, session.sequence == drag else { return }
        tabFileDrag = nil
        session.dismiss()
        for origin in session.shown {
            guard tabFileDrag == nil, canChangeTabs else { return }
            if let original = origin.tab, let side = side(of: original), sides[side].container === origin.side,
               !isOnShow(original) { showTab(original) }
        }
        if tabFileDrag == nil, let source = session.focused, isOnShow(source) { focusTab(source) }
    }
}

/// A drag can cross several tabs and both sides before it ends. Remember the initial tabs once.
final class TabFileDrag: BrowserDropPreview {
    struct Origin {
        weak var tab: Pane?
        weak var side: PaneSideViewController?
    }

    let sequence: Int
    let shown: [Origin]
    private(set) weak var focused: Pane?
    private weak var window: BrowserWindowController?
    private weak var target: Pane?
    private var revision = 0
    private(set) var folders: TabDropFolders?

    init(sequence: Int, window: BrowserWindowController, continuing previous: TabFileDrag?) {
        self.sequence = sequence
        self.window = window
        if let previous {
            shown = previous.shown
            focused = previous.focused
        } else {
            shown = window.sides.map { Origin(tab: $0.pane, side: $0.container) }
            focused = window.pane
        }
    }

    func show(_ tab: Pane) {
        target = tab
        revision = tab.browser.navigationRevision
        tab.browser.tabFileDrag = self
    }

    func receiver(for drag: Int) -> BrowserViewController? {
        guard drag == sequence, let window, window.tabFileDrag === self, window.canChangeTabs,
              let target, window.isOnShow(target), target.displayedFolder != nil else { return nil }
        let browser = target.browser
        guard browser.tabFileDrag === self, browser.navigationRevision == revision,
              browser.isLoaded, !browser.isLoadingFolder, browser.loadError == nil else { return nil }
        return browser
    }

    func receiver(for drag: Int, from browser: BrowserViewController) -> BrowserViewController? {
        guard browser === (folders?.browser ?? target?.browser) else { return nil }
        return receiver(for: drag)
    }

    func browserLeft(_ browser: BrowserViewController) {
        guard target?.browser === browser else { return }
        if window?.tabFileDrag === self { window?.tabFileDrag = nil }
        dismiss()
    }

    /// Keep the real tab's selection, columns, history and watches in place. It owns the drop, so taking
    /// down a temporary listing never cancels the disk checks for the files just released there.
    func open(_ folder: URL, drag: Int, from source: BrowserViewController) {
        guard let browser = receiver(for: drag, from: source), let root = browser.displayedDirectory else { return }
        if folders == nil {
            let overlay = TabDropFolders(over: browser, drag: self, root: root)
            guard receiver(for: drag) === browser, folders == nil else { return overlay.stop() }
            folders = overlay
        }
        folders?.enter(folder)
    }

    func up() {
        guard let folders else { return }
        if !folders.back() { closeFolders() }
    }

    private func closeFolders() {
        let previous = folders
        folders = nil
        previous?.stop()
    }

    func dismiss() {
        if let browser = target?.browser, browser.tabFileDrag === self {
            browser.tabFileDrag = nil
            browser.springLoader.cancel()
        }
        target = nil
        closeFolders()
    }
}

/// Only a drag that has descended into a folder sees this row. It is not a file, cannot become part
/// of a selection and leads back along the actual route, including through a folder link.
final class TabDropFolders: NSView {
    let browser: BrowserViewController
    let upRow = TabDropParentRow()
    private var path: [URL]

    init(over owner: BrowserViewController, drag: TabFileDrag, root: URL) {
        path = [root]
        browser = BrowserViewController(services: owner.services, previewing: drag)
        super.init(frame: owner.view.bounds)
        autoresizingMask = [.width, .height]
        clipsToBounds = true
        upRow.drag = drag
        browser.loadViewIfNeeded()
        browser.restoreMode(owner.effectiveMode)
        for child in [upRow, browser.view] {
            child.translatesAutoresizingMaskIntoConstraints = false
            addSubview(child)
        }
        NSLayoutConstraint.activate([
            upRow.leadingAnchor.constraint(equalTo: leadingAnchor),
            upRow.trailingAnchor.constraint(equalTo: trailingAnchor),
            upRow.topAnchor.constraint(equalTo: topAnchor),
            upRow.heightAnchor.constraint(equalToConstant: 28),
            browser.view.topAnchor.constraint(equalTo: upRow.bottomAnchor),
            browser.view.leadingAnchor.constraint(equalTo: leadingAnchor),
            browser.view.trailingAnchor.constraint(equalTo: trailingAnchor),
            browser.view.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        owner.view.addSubview(self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    // With the system theme the usual surface binding is transparent. The tab's original
    // column headers must never show through the path or the temporary file list.
    nonisolated override var isOpaque: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        ThemeStyle.surface(.content).setFill()
        dirtyRect.fill()
    }

    func stop() {
        browser.tabFileDrag = nil
        upRow.drag = nil
        browser.stopBackgroundWork()
        removeFromSuperview()
    }

    func enter(_ folder: URL) {
        path.append(folder)
        showFolder()
    }

    func back() -> Bool {
        guard path.count > 2 else { return false }
        path.removeLast()
        showFolder()
        return true
    }

    private func showFolder() {
        guard let current = path.last, let parent = path.dropLast().last else { return }
        upRow.show(parent: parent, current: current)
        browser.load(current)
    }
}

final class TabDropParentRow: NSView {
    weak var drag: TabFileDrag?
    private let label = NSTextField(labelWithString: "")
    private(set) var parentFolder: URL?
    var hover = SpringLoader.Hover()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        label.setContentCompressionResistancePriority(.init(100), for: .horizontal)
        label.lineBreakMode = .byTruncatingMiddle
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        registerForDraggedTypes(FileDrop.types)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        ThemeStyle.surface(.alternatingRow).setFill()
        dirtyRect.fill()
        ThemeStyle.border.setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: 1).fill()
    }

    func show(parent: URL, current: URL) {
        clear()
        parentFolder = parent
        label.stringValue = "↑  ..    " + parent.lastPathComponent + "  ›  " + current.lastPathComponent
        label.setAccessibilityLabel(String(localized: "Enclosing Folder") + " " + parent.lastPathComponent)
    }

    override func wantsPeriodicDraggingUpdates() -> Bool { true }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard drag?.sequence == sender.draggingSequenceNumber else { return [] }
        hover.begin(sender)
        hover.schedule()
        return draggingUpdated(sender)
    }

    // After springing up, the next parent can occupy the same spot. A still pointer must neither
    // climb again nor release into that new parent without first leaving and re-entering the row.
    private func drop(_ sender: NSDraggingInfo) -> PaneTabFileDrop? {
        guard hover.owns(sender), let entered = parentFolder, drag?.folders?.upRow === self,
              let receiver = drag?.receiver(for: sender.draggingSequenceNumber) else { return nil }
        return PaneTabFileDrop(sender, into: entered, receiver: receiver)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard let drop = drop(sender) else { return [] }
        if hover.takeOpening() {
            clear()
            drag?.up()
            return []
        }
        layer?.borderColor = ThemeStyle.accent.cgColor
        layer?.borderWidth = drop.operation.isEmpty ? 0 : 2
        return drop.operation
    }

    private func clear() {
        hover.end()
        layer?.borderWidth = 0
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        if let sender, !hover.owns(sender) { return }
        clear()
    }
    override func draggingEnded(_ sender: NSDraggingInfo) {
        DragFacts.end(sender)
        draggingExited(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        defer { draggingExited(sender) }
        return drop(sender)?.accept(sender) ?? false
    }
}
