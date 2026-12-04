import AppKit

/// Virtualized, full-width rows. Source text stays on a single baseline with the two line-number gutters.
final class GitPatchView: NSView, NSTableViewDataSource, NSTableViewDelegate {
    private let scroll = NSScrollView()
    private let table = NSTableView()
    private let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("patch"))
    private let message = NSTextField(wrappingLabelWithString: "")
    private var patch: GitPatch?
    private var contentWidth: CGFloat = 0
    private var wraps = false
    private var wrapping: GitPatchWrapping?
    private var requestedWidth: CGFloat?
    private(set) var wrapRequest: Task<Void, Never>?
    private static let minimumWrapWidth: CGFloat = 48
    // Gutters, sign, trailing padding and the text field's own insets.
    private static let codeInsets: CGFloat = 120
    fileprivate static let codeFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)

    override init(frame: NSRect) {
        super.init(frame: frame)
        table.headerView = nil
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .noColumnAutoresizing
        column.resizingMask = []
        column.maxWidth = 100_000
        table.rowHeight = 20
        table.style = .plain
        table.intercellSpacing = .zero
        table.allowsMultipleSelection = true
        table.usesAlternatingRowBackgroundColors = false
        table.dataSource = self
        table.delegate = self
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = table
        addSubview(scroll)
        message.textColor = .secondaryLabelColor
        message.alignment = .center
        message.translatesAutoresizingMaskIntoConstraints = false
        addSubview(message)
        NSLayoutConstraint.activate([
            message.centerXAnchor.constraint(equalTo: centerXAnchor), message.centerYAnchor.constraint(equalTo: centerYAnchor),
            message.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -32),
        ])
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        scroll.frame = bounds
        let viewport = scroll.contentSize.width
        let width = wraps ? viewport : max(viewport, contentWidth)
        if abs(column.width - width) > 0.5 { column.width = width }
        if wraps, viewport > Self.codeInsets { scheduleWrap(width: max(Self.minimumWrapWidth, floor(viewport - Self.codeInsets))) }
    }

    func setWrapping(_ enabled: Bool) {
        guard wraps != enabled else { return }
        wraps = enabled
        stopWrapping()
        scroll.hasHorizontalScroller = !enabled
        if !enabled, wrapping != nil { applyWrapping(nil) }
        needsLayout = true
    }

    func stopWrapping() {
        wrapRequest?.cancel()
        wrapRequest = nil
        requestedWidth = nil
    }

    private func scheduleWrap(width: CGFloat) {
        guard let patch, requestedWidth != width else { return }
        stopWrapping()
        requestedWidth = width
        let font = Self.codeFont
        wrapRequest = Task { [weak self] in
            let measured = await GitPatchWrapping.layout(patch, width: width, fontName: font.fontName, size: font.pointSize)
            guard !Task.isCancelled, let self, let measured else { return }
            wrapRequest = nil
            applyWrapping(measured)
        }
    }

    private func logicalLine(_ row: Int) -> Int { wrapping?.rows[row].line ?? row }

    private func selectedLines() -> IndexSet {
        var lines = IndexSet()
        let valid = table.selectedRowIndexes.intersection(IndexSet(integersIn: 0..<numberOfRows(in: table)))
        for range in valid.rangeView {
            lines.insert(integersIn: logicalLine(range.lowerBound)...logicalLine(range.upperBound - 1))
        }
        return lines
    }

    private func applyWrapping(_ measured: GitPatchWrapping?) {
        guard let patch, !patch.lines.isEmpty else { wrapping = measured; return }
        let visible = scroll.documentVisibleRect
        let top = min(max(0, table.row(at: visible.origin)), numberOfRows(in: table) - 1)
        let line = logicalLine(top)
        let offset = wrapping?.rows[top].offset ?? 0
        let inset = max(0, visible.minY - table.rect(ofRow: top).minY)
        let selected = selectedLines()
        wrapping = measured
        table.reloadData()
        var selection = IndexSet()
        for range in selected.rangeView {
            let from = measured?.firstRow(of: range.lowerBound) ?? range.lowerBound
            let to = measured?.firstRow(of: range.upperBound) ?? range.upperBound
            selection.insert(integersIn: from..<to)
        }
        table.selectRowIndexes(selection, byExtendingSelection: false)
        let row = measured?.row(of: line, near: offset) ?? line
        table.scroll(NSPoint(x: 0, y: table.rect(ofRow: row).minY + inset))
    }

    func show(_ result: GitPatch.Result?, loading: Bool = false) {
        stopWrapping()
        table.deselectAll(nil)
        wrapping = nil
        let title: String
        if case .patch(let value) = result {
            patch = value
            title = ""
        } else {
            patch = nil
            title = Self.message(for: result, loading: loading)
        }
        message.stringValue = title
        message.isHidden = patch != nil
        scroll.isHidden = patch == nil
        contentWidth = CGFloat(patch?.longestLine ?? 0) * 9 + 116
        table.reloadData()
        scroll.contentView.scroll(to: .zero)
        needsLayout = true
    }

    private static func message(for result: GitPatch.Result?, loading: Bool) -> String {
        switch result {
        case .binary: String(localized: "Binary file")
        case .tooLarge: String(localized: "This diff is too large to display.")
        case .conflict: String(localized: "Compare against HEAD to view this conflict.")
        case .directory: String(localized: "Select a file inside this folder to see its changes.")
        case .unavailable: String(localized: "Couldn’t read this change.")
        case .emptyFile: String(localized: "Empty file")
        case .empty, .patch: String(localized: "No changes")
        case nil: loading ? String(localized: "Loading…") : String(localized: "No changes")
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { wrapping?.rows.count ?? patch?.lines.count ?? 0 }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let patch, row >= 0, row < numberOfRows(in: tableView) else { return nil }
        let fragment = wrapping?.rows[row]
        let line = patch.lines[fragment?.line ?? row]
        let id = column.identifier
        let cell = tableView.makeView(withIdentifier: id, owner: self) as? GitPatchCell ?? GitPatchCell()
        cell.identifier = id
        cell.show(line, fragment: fragment)
        return cell
    }

    func selectedText() -> String? {
        guard let patch, !table.selectedRowIndexes.isEmpty else { return nil }
        return selectedLines().map { patch.lines[$0].text }.joined(separator: "\n")
    }
}

private final class GitPatchCell: NSTableCellView {
    private let old = NSTextField(labelWithString: "")
    private let new = NSTextField(labelWithString: "")
    private let sign = NSTextField(labelWithString: "")
    private let code = NSTextField(labelWithString: "")
    private var tint: NSColor?
    private var annotatesPatch = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        let font = GitPatchView.codeFont
        for label in [old, new, sign, code] {
            label.font = font
            label.usesSingleLineMode = true
            label.lineBreakMode = .byClipping
            label.translatesAutoresizingMaskIntoConstraints = false
            addSubview(label)
            label.centerYAnchor.constraint(equalTo: centerYAnchor).isActive = true
        }
        for number in [old, new] {
            number.alignment = .right
            number.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            number.widthAnchor.constraint(equalToConstant: 40).isActive = true
        }
        sign.alignment = .center
        NSLayoutConstraint.activate([
            old.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2), new.leadingAnchor.constraint(equalTo: old.trailingAnchor),
            sign.leadingAnchor.constraint(equalTo: new.trailingAnchor, constant: 8), sign.widthAnchor.constraint(equalToConstant: 17),
            code.leadingAnchor.constraint(equalTo: sign.trailingAnchor, constant: 4),
            code.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
        ])
        textField = code
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    func show(_ line: GitPatch.Line, fragment: GitPatchWrapping.Fragment?) {
        old.stringValue = line.old.map(String.init) ?? ""
        new.stringValue = line.new.map(String.init) ?? ""
        (sign.stringValue, tint) = switch line.kind {
        case .added: ("+", .systemGreen)
        case .removed: ("−", .systemRed)
        case .hunk: ("⋯", .systemBlue)
        case .context, .note: ("", nil)
        }
        if let fragment, fragment.offset > 0 {
            old.stringValue = ""
            new.stringValue = ""
            sign.stringValue = ""
        }
        code.stringValue = fragment?.text ?? line.displayText
        annotatesPatch = line.kind == .hunk || line.kind == .note
        updateColors()
    }

    override var backgroundStyle: NSView.BackgroundStyle { didSet { updateColors() } }

    private func updateColors() {
        let selected = backgroundStyle == .emphasized
        for number in [old, new] { number.textColor = selected ? .alternateSelectedControlTextColor : .secondaryLabelColor }
        sign.textColor = selected ? .alternateSelectedControlTextColor : tint ?? .labelColor
        code.textColor = selected ? .alternateSelectedControlTextColor : annotatesPatch ? .secondaryLabelColor : .labelColor
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        if let tint, backgroundStyle != .emphasized {
            tint.withAlphaComponent(0.13).setFill()
            dirtyRect.intersection(bounds).fill()
            tint.withAlphaComponent(0.09).setFill()
            dirtyRect.intersection(NSRect(x: 0, y: 0, width: 87, height: bounds.height)).fill()
        }
        super.draw(dirtyRect)
    }
}
