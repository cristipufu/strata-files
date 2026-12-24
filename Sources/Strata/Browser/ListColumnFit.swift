import AppKit

/// The widths wanted for this visit survive temporary reductions in a narrow pane.
@MainActor final class ListColumnFit {
    enum Layout { case constrain, fillName, fitText }

    static let maximumWidth: CGFloat = 320
    private static let sortIndicatorSpace: CGFloat = 20
    private static let shrinkOrder: [NSUserInterfaceItemIdentifier] = [
        .kind, .tags, .location, .fileExtension, .dimensions, .width, .height, .duration, .added, .created, .modified, .name
    ]

    private var measured: [NSUserInterfaceItemIdentifier: CGFloat] = [:]
    private var manual: [NSUserInterfaceItemIdentifier: CGFloat] = [:]
    private var pending: Task<Void, Never>?
    private var layingOut = false
    private(set) var isClosed = false
    private(set) var listWidth: CGFloat?

    isolated deinit { pending?.cancel() }

    var isScheduled: Bool { pending != nil }

    func pause() {
        pending?.cancel()
        pending = nil
        listWidth = nil
    }

    func close() {
        isClosed = true
        reset()
    }

    func reset() {
        pause()
        measured.removeAll()
        manual.removeAll()
    }

    func schedule(_ fit: @escaping @MainActor () -> Void) {
        guard !isClosed, pending == nil else { return }
        pending = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            pending = nil
            fit()
        }
    }

    func resizeByHand(_ column: NSTableColumn) {
        guard !layingOut, column.width.isFinite else { return }
        manual[column.identifier] = column.width
    }

    /// Only a new maximum from a displayed cell needs another pass.
    func show(_ width: CGFloat, in id: NSUserInterfaceItemIdentifier) -> Bool {
        guard manual[id] == nil, width.isFinite else { return false }
        let bounded = min(width, Self.maximumWidth)
        guard bounded > measured[id, default: 0] else { return false }
        measured[id] = bounded
        return true
    }

    func width(for column: NSTableColumn) -> CGFloat? {
        if let width = manual[column.identifier] { return width }
        guard let text = measured[column.identifier] else { return nil }
        let title = ceil(column.headerCell.cellSize.width) + Self.sortIndicatorSpace
        return max(column.minWidth, min(Self.maximumWidth, max(text, title)))
    }

    /// Compute final widths before changing any column. AppKit can lay out again during a resize.
    func layout(_ list: NSOutlineView, in width: CGFloat, using mode: Layout) {
        guard !isClosed, !layingOut, width.isFinite, width > 0 else { return }
        layingOut = true
        defer { layingOut = false }
        let visible = list.tableColumns.filter { !$0.isHidden }
        let space = width - list.intercellSpacing.width * CGFloat(visible.count + 1)
        if mode == .fitText { listWidth = width }
        var widths = preferredWidths(for: visible, in: space, using: mode)
        shrink(&widths, in: list, to: space)
        for column in visible {
            if let fitted = widths[column.identifier], fitted.isFinite, column.width != fitted { column.width = fitted }
        }
    }

    private func preferredWidths(for visible: [NSTableColumn], in space: CGFloat,
                                 using mode: Layout) -> [NSUserInterfaceItemIdentifier: CGFloat] {
        var widths: [NSUserInterfaceItemIdentifier: CGFloat] = [:]
        for column in visible {
            let preferred = mode == .fitText ? self.width(for: column) : nil
            widths[column.identifier] = preferred ?? column.width
        }
        let fillName = mode == .fillName || (mode == .fitText && manual[.name] == nil)
        if fillName, let name = visible.first(where: { $0.identifier == .name }) {
            widths[.name] = 0
            widths[.name] = max(name.minWidth, space - widths.values.reduce(0, +))
        }
        return widths
    }

    private func shrink(_ widths: inout [NSUserInterfaceItemIdentifier: CGFloat], in list: NSOutlineView, to space: CGFloat) {
        var excess = widths.values.reduce(0, +) - space
        guard excess > 1 else { return }
        for id in Self.shrinkOrder {
            guard excess > 0 else { break }
            guard let desired = widths[id], let column = list.tableColumn(withIdentifier: id) else { continue }
            let reduction = min(excess, max(0, desired - column.minWidth))
            widths[id] = desired - reduction
            excess -= reduction
        }
    }
}

extension BrowserViewController {
    private var listCanFit: Bool {
        isViewLoaded && !columnFit.isClosed && !outlineScrollView.isHidden && !isLoadingFolder && isOnShow()
    }

    func layoutListColumns() {
        guard listCanFit else { return }
        let width = outlineScrollView.contentView.bounds.width
        let refit = preferences.fitColumnWidths && columnFit.listWidth != width
        columnFit.layout(outlineView, in: width, using: refit ? .fitText : .constrain)
    }

    func fitNameColumn() {
        let fitText = preferences.fitColumnWidths && listCanFit
        columnFit.layout(outlineView, in: outlineScrollView.contentView.bounds.width, using: fitText ? .fitText : .fillName)
    }

    @objc func fitColumnWidthsChanged() {
        columnFit.reset()
        fitVisibleListColumns()
    }

    func fitVisibleListColumns() {
        guard listCanFit, preferences.fitColumnWidths else { return }
        let columns = outlineView.tableColumns.enumerated().filter { !$1.isHidden && $1.identifier != .name }
        outlineView.enumerateAvailableRowViews { row, _ in
            for (index, column) in columns {
                if let cell = row.existingCell(at: index) as? TextCellView { self.fitColumn(column, to: cell) }
            }
        }
        if !columnFit.isScheduled { layoutListColumns() }
    }

    func fitColumn(_ column: NSTableColumn, to cell: TextCellView) {
        guard listCanFit, preferences.fitColumnWidths, columnFit.show(cell.fittingTextWidth, in: column.identifier) else { return }
        columnFit.schedule { [weak self] in
            guard let self, listCanFit, preferences.fitColumnWidths else { return }
            fitNameColumn()
        }
    }

    func outlineViewColumnDidResize(_ notification: Notification) {
        guard preferences.fitColumnWidths, let column = notification.userInfo?["NSTableColumn"] as? NSTableColumn,
              let header = outlineView.headerView, header.resizedColumn >= 0,
              outlineView.column(withIdentifier: column.identifier) == header.resizedColumn else { return }
        columnFit.resizeByHand(column)
    }
}
