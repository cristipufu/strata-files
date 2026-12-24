import AppKit

extension BrowserWindowController {
    func previewTab(_ tab: Pane, drag: Int) {
        if let previous = tabFileDrag, previous.sequence != drag { endTabPreview(drag: previous.sequence) }
        let session = tabFileDrag ?? TabFileDrag(sequence: drag, window: self)
        guard focusTab(tab) else { return }
        tabFileDrag = session
        session.show(tab)
    }

    func endTabPreview(drag: Int) {
        guard let session = tabFileDrag, session.sequence == drag else { return }
        tabFileDrag = nil
        session.dismiss()
        guard canChangeTabs else { return }
        for id in session.shown {
            if let original = tab(withID: id), !isOnShow(original) { showTab(original) }
        }
        if let source = tab(withID: session.focused), isOnShow(source) { focusTab(source) }
    }
}

/// A drag can cross several tabs and both sides before it ends. Remember the initial tabs once.
final class TabFileDrag {
    let sequence: Int
    let shown: [ObjectIdentifier]
    let focused: ObjectIdentifier
    private weak var target: Pane?
    private var revision = 0
    private(set) var folders: TabDropFolders?

    init(sequence: Int, window: BrowserWindowController) {
        self.sequence = sequence
        shown = window.panes.map(ObjectIdentifier.init)
        focused = ObjectIdentifier(window.pane)
    }

    func show(_ tab: Pane) {
        dismiss()
        target = tab
        revision = tab.browser.navigationRevision
        tab.browser.tabFileDrag = self
    }

    func receiver(for drag: Int) -> BrowserViewController? {
        guard drag == sequence, let browser = target?.browser, browser.navigationRevision == revision,
              browser.isOnShow() else { return nil }
        return browser
    }

    /// Keep the real tab's selection, columns, history and watches in place. It owns the drop, so taking
    /// down a temporary listing never cancels the disk checks for the files just released there.
    func open(_ folder: URL, drag: Int) {
        guard let browser = receiver(for: drag), let root = browser.displayedDirectory else { return }
        if folders == nil { folders = TabDropFolders(over: browser, drag: self, root: root) }
        folders?.enter(folder)
    }

    func up() {
        guard let folders else { return }
        if !folders.back() { closeFolders() }
    }

    private func closeFolders() {
        folders?.browser.stopBackgroundWork()
        folders?.removeFromSuperview()
        folders = nil
    }

    func dismiss() {
        closeFolders()
        target?.browser.tabFileDrag = nil
        target = nil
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
        browser = BrowserViewController(services: owner.services)
        super.init(frame: owner.view.bounds)
        autoresizingMask = [.width, .height]
        clipsToBounds = true
        browser.tabFileDrag = drag
        browser.previewDropReceiver = { [weak self, weak drag] sequence in
            guard let self, drag?.folders === self else { return nil }
            return drag?.receiver(for: sequence)
        }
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
    required init?(coder: NSCoder) { fatalError() }

    // With the system theme the usual surface binding is transparent. The tab's original
    // column headers must never show through the path or the temporary file list.
    override var isOpaque: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        ThemeStyle.surface(.content).setFill()
        dirtyRect.fill()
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
        let current = path[path.count - 1]
        upRow.show(parent: path[path.count - 2], current: current)
        browser.load(current)
    }
}

final class TabDropParentRow: NSView {
    weak var drag: TabFileDrag?
    private let label = NSTextField(labelWithString: "")
    private(set) var parentFolder: URL?
    var dragTime: () -> TimeInterval = { CACurrentMediaTime() }
    var springDelay: () -> TimeInterval? = { SpringLoader.delay }
    private var opensAt: TimeInterval?
    private var entered: URL?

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
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        ThemeStyle.surface(.alternatingRow).setFill()
        dirtyRect.fill()
        ThemeStyle.border.setFill()
        NSRect(x: 0, y: 0, width: bounds.width, height: 1).fill()
    }

    func show(parent: URL, current: URL) {
        parentFolder = parent
        label.stringValue = "↑  ..    " + parent.lastPathComponent + "  ›  " + current.lastPathComponent
        label.setAccessibilityLabel(String(localized: "Enclosing Folder") + " " + parent.lastPathComponent)
    }

    override func wantsPeriodicDraggingUpdates() -> Bool { true }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        entered = parentFolder
        opensAt = springDelay().map { dragTime() + $0 }
        return draggingUpdated(sender)
    }

    // After springing up, the next parent can occupy the same spot. A still pointer must neither
    // climb again nor release into that new parent without first leaving and re-entering the row.
    private func drop(_ sender: NSDraggingInfo) -> PaneTabFileDrop? {
        guard let entered, entered == parentFolder, drag?.folders?.upRow === self,
              let receiver = drag?.receiver(for: sender.draggingSequenceNumber) else { return nil }
        return PaneTabFileDrop(sender, into: entered, receiver: receiver)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard let drop = drop(sender) else { return [] }
        if let opensAt, dragTime() >= opensAt {
            clear()
            drag?.up()
            return []
        }
        layer?.borderColor = ThemeStyle.accent.cgColor
        layer?.borderWidth = drop.operation.isEmpty ? 0 : 2
        return drop.operation
    }

    private func clear() {
        entered = nil
        opensAt = nil
        layer?.borderWidth = 0
    }

    override func draggingExited(_ sender: NSDraggingInfo?) { clear() }
    override func draggingEnded(_ sender: NSDraggingInfo) { clear() }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        defer { clear() }
        return drop(sender)?.accept(sender) ?? false
    }
}
