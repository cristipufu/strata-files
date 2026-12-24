import AppKit
import StrataModel

/// With "Automatically fit columns to filenames" on: how wide each list column's text needs it to be in the folder
/// shown. Only rows that have been on screen are measured, so a large folder costs nothing extra, and a column grows
/// but never shrinks while you scroll.
struct ListColumnFit {
    /// A long path, tag list or kind can't push Name out of the list.
    static let maximumWidth: CGFloat = 320

    private var needed: [NSUserInterfaceItemIdentifier: CGFloat] = [:]
    private var resizedByHand: Set<NSUserInterfaceItemIdentifier> = []
    var isScheduled = false
    /// The list's width when the columns were last fitted.
    var listWidth: CGFloat = 0

    /// Another folder or results: earlier text and widths set by hand no longer count.
    mutating func reset() {
        needed = [:]
        resizedByHand = []
    }

    mutating func resizeByHand(_ id: NSUserInterfaceItemIdentifier) { resizedByHand.insert(id) }
    func isResizedByHand(_ id: NSUserInterfaceItemIdentifier) -> Bool { resizedByHand.contains(id) }

    /// Records a shown text's width; true when its column must grow for it.
    mutating func show(_ width: CGFloat, in id: NSUserInterfaceItemIdentifier) -> Bool {
        guard width > needed[id] ?? 0 else { return false }
        needed[id] = width
        return true
    }

    /// The width for `column`, title and sort arrow included; nil keeps its width (nothing shown yet, or set by hand).
    @MainActor func width(for column: NSTableColumn) -> CGFloat? {
        guard !resizedByHand.contains(column.identifier), let text = needed[column.identifier] else { return nil }
        let title = ceil(column.headerCell.cellSize.width) + 20
        return max(column.minWidth, title, min(text, Self.maximumWidth))
    }
}

extension BrowserViewController {
    var fitsColumnsToText: Bool { preferences.fitColumnWidths }

    /// Turned on, the rows on screen are measured now; turned off, the columns stay as they are and yours to resize.
    @objc func fitColumnWidthsChanged() {
        columnFit.reset()
        guard isViewLoaded, fitsColumnsToText else { return }
        let columns = outlineView.tableColumns.enumerated().filter { !$1.isHidden && $1.identifier != .name }
        outlineView.enumerateAvailableRowViews { row, _ in
            for (index, column) in columns {
                if let cell = row.existingCell(at: index) as? TextCellView { self.fitColumn(column, to: cell) }
            }
        }
    }

    /// Notes the text a row shows in `column`, and fits the columns once this pass over the rows is done.
    func fitColumn(_ column: NSTableColumn, to cell: TextCellView) {
        guard fitsColumnsToText, columnFit.show(cell.fittingTextWidth, in: column.identifier), !columnFit.isScheduled else { return }
        columnFit.isScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            columnFit.isScheduled = false
            if fitsColumnsToText { fitColumnsToText() }
        }
    }

    /// Every column as wide as its text, Name with the rest. In a narrow list, columns then give up width as before.
    func fitColumnsToText() {
        for column in outlineView.tableColumns where !column.isHidden && column.identifier != .name {
            if let width = columnFit.width(for: column), width != column.width { column.width = width }
        }
        if !columnFit.isResizedByHand(.name) { fitNameColumn() }
        fitColumnsToWidth()
        columnFit.listWidth = outlineScrollView.contentView.bounds.width
    }

    func outlineViewColumnDidResize(_ notification: Notification) {
        guard let column = notification.userInfo?["NSTableColumn"] as? NSTableColumn, let header = outlineView.headerView,
              header.resizedColumn >= 0, outlineView.column(withIdentifier: column.identifier) == header.resizedColumn else { return }
        columnFit.resizeByHand(column.identifier)
    }
}
