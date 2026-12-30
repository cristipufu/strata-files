import AppKit

/// The file list. Typing filters the folder instead of jumping to the first match; Return and Space follow Finder.
class FileOutlineView: NSOutlineView, FileViewDragSource {
    var onType: ((String) -> Void)?
    var onBackspace: (() -> Bool)?
    var onEscape: (() -> Bool)?
    var onReturn: (() -> Void)?
    var onSpace: ((FileViewKey) -> Void)?
    var contextMenu: ((_ background: Bool) -> NSMenu?)?
    /// Tab with no modifiers (switches panes in dual-pane mode); nil keeps the default key-view loop.
    /// Tab; return false to let it move focus to the next control as usual.
    var onTab: (() -> Bool)?
    /// A drag left the list or ended.
    var onDragEnd: (() -> Void)?
    /// A drag is over the list, from when it enters until it leaves, drops or ends.
    private(set) var isReceivingDrag = false
    /// A second, slower click on the name of the only selected row (Finder's click to rename).
    var onNameClick: ((Int) -> Void)?
    var onBackgroundDoubleClick: (() -> Bool)?
    /// ⌘-double-click on a row: true when it was handled (a folder opened in a new tab), so the click goes no further.
    var onCommandDoubleClick: ((Int) -> Bool)?
    let copies: CopyProviders
    private let clickToRename = ClickToRename()
    private let keyboardFocus = FileKeyboardFocus()

    init(copies: CopyProviders) {
        self.copies = copies
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        ThemeStyle.refreshHeaderAppearance(in: self)
    }

    /// The name's column, the outline's (the one with the disclosure triangles); nil while the list has none.
    private var nameColumn: Int? {
        guard let outlineTableColumn else { return nil }
        let column = column(withIdentifier: outlineTableColumn.identifier)
        return column >= 0 ? column : nil
    }

    override func mouseDown(with event: NSEvent) {
        keyboardFocus.reset()
        // AppKit's row double-action can replace the listing before mouseDown returns.
        if event.clickCount == 2, handleBackgroundDoubleClick(at: convert(event.locationInWindow, from: nil)) {
            clickToRename.cancel()
            return
        }
        if event.isCommandDoubleClick {
            let row = row(at: convert(event.locationInWindow, from: nil))
            if row >= 0, onCommandDoubleClick?(row) == true {
                clickToRename.cancel()
                return
            }
        }
        let item = nameColumn.flatMap { ClickToRename.nameRow(in: self, column: $0, for: event) }
            .flatMap { self.item(atRow: $0) as AnyObject? }
        super.mouseDown(with: event)
        clickToRename.clicked(event, armed: item != nil, in: self) { [weak self] in
            guard let self, let item, window?.isKeyWindow == true, window?.firstResponder === self else { return }
            let row = row(forItem: item)
            if row >= 0, selectedRowIndexes == IndexSet(integer: row) { onNameClick?(row) }
        }
    }

    /// Rows reach across the list, so only the space below the last row is background. Items are opened by
    /// `doubleAction`.
    @discardableResult
    func handleBackgroundDoubleClick(at point: NSPoint) -> Bool {
        row(at: point) < 0 && onBackgroundDoubleClick?() == true
    }

    /// Like Finder, only a file's icon and name pick it up. A drag from anywhere else in a row selects the rows it
    /// crosses instead of moving the file.
    override func canDragRows(with rowIndexes: IndexSet, at mouseDownPoint: NSPoint) -> Bool {
        let row = row(at: mouseDownPoint)
        guard let nameColumn, row >= 0, column(at: mouseDownPoint) == nameColumn,
              let cell = view(atColumn: nameColumn, row: row, makeIfNecessary: false) as? NameCellView,
              cell.isDragHandle(at: cell.convert(mouseDownPoint, from: self)) else { return false }
        return super.canDragRows(with: rowIndexes, at: mouseDownPoint)
    }

    override func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        FileDrop.sourceMask(super.draggingSession(session, sourceOperationMaskFor: context), session, copies: copies)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        isReceivingDrag = true
        return super.draggingEntered(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        isReceivingDrag = false
        return super.performDragOperation(sender)
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        isReceivingDrag = false
        super.draggingExited(sender)
        onDragEnd?()
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        DragFacts.end(sender)
        isReceivingDrag = false
        // No super: NSTableView doesn't implement this optional NSDraggingDestination method, and calling it throws
        // inside the drag's completion, which leaves the app unable to start another drag.
        onDragEnd?()
    }

    private func keyboardKey(at row: Int) -> FilePathKey? {
        guard (0..<numberOfRows).contains(row), let node = item(atRow: row) as? FileNode,
              FileNode.isFile(node) else { return nil }
        return node.entry.fileViewKey
    }

    override func layout() {
        super.layout()
        keyboardFocus.update(in: self, keyAt: keyboardKey, frameAt: fileKeyboardFrame)
    }

    override func resignFirstResponder() -> Bool {
        let result = super.resignFirstResponder()
        if result { keyboardFocus.reset() }
        return result
    }

    override func keyDown(with event: NSEvent) {
        clickToRename.cancel()
        if keyboardFocus.handle(event, in: self, count: numberOfRows, selected: selectedRowIndexes.last,
                                keyAt: keyboardKey, frameAt: fileKeyboardFrame, toggle: toggleKeyboardRow) { return }
        keyboardFocus.reset()
        switch FileViewKey.from(event) {
        case .returnKey:
            onReturn?()
            return
        case .space:
            onSpace?(.space)
            return
        case .heldSpace:
            onSpace?(.heldSpace)
            return
        case .tab:
            if onTab?() == true { return }
        case .escape:
            if onEscape?() == true { return }
        case .backspace:
            if onBackspace?() == true { return }
        case .type(let chars):
            onType?(chars)
            return
        case nil:
            break
        }
        super.keyDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        clickToRename.cancel()
        guard focusForFileContextMenu() else { return nil }
        let row = self.row(at: convert(event.locationInWindow, from: nil))
        if row >= 0, !FileNode.isFile(item(atRow: row)) {
            deselectAll(nil)
            return nil
        }
        if row >= 0, !selectedRowIndexes.contains(row) {
            selectRowIndexes([row], byExtendingSelection: false)
        } else if row < 0 {
            deselectAll(nil)
        }
        return contextMenu?(row < 0)
    }
}
