import AppKit

/// An immutable snapshot of both selections in visual order, including a leave and return to the same folder.
struct SelectedFilePair: Equatable {
    let left: URL
    let right: URL
    let leftRevision: Int
    let rightRevision: Int

    init?(panes: [Pane]) {
        guard panes.count == 2, let first = Self.file(in: panes[0]), let second = Self.file(in: panes[1]),
              first.lexicallyStandardized != second.lexicallyStandardized else { return nil }
        left = first
        right = second
        leftRevision = panes[0].browser.navigationRevision
        rightRevision = panes[1].browser.navigationRevision
    }

    private static func file(in pane: Pane) -> URL? {
        let entries = pane.browser.selectedEntries
        guard entries.count == 1, let file = entries.first, file.isRegular, !file.isAlias, !file.isSymlink,
              !ReadOnlyCopies.contains(file.url, copies: pane.browser.services.copies) else { return nil }
        return file.url
    }
}

/// A sheet owns one cancellable comparison. Rows are prepared off the main actor and materialized as they scroll.
final class SelectedFilesController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    let pair: SelectedFilePair
    typealias Reader = @Sendable (URL, URL) async throws -> SelectedFileComparison.Outcome
    private let preferences: Prefs
    private var toolRequest: Task<Void, Never>?
    private let tool = NSComboBox()
    private let toolOutput = NSTextView.scrollableTextView()
    private let toolStatus = NSTextField(labelWithString: "")
    private let read: Reader
    private(set) var request: Task<Void, Never>?
    private let table = NSTableView()
    private let status = NSTextField(labelWithString: "")
    private let previous = NSButton(title: String(localized: "Previous"), target: nil, action: nil)
    private let next = NSButton(title: String(localized: "Next"), target: nil, action: nil)
    private var rows = LineDiff.Columns()

    init(pair: SelectedFilePair, preferences: Prefs, read: @escaping Reader = { try await SelectedFileComparison.compare(left: $0, right: $1) }) {
        self.preferences = preferences
        self.pair = pair
        self.read = read
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }
    isolated deinit { stop() }

    override func loadView() {
        table.dataSource = self
        table.delegate = self
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.usesAlternatingRowBackgroundColors = true
        for (id, url) in [("left", pair.left), ("right", pair.right)] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            column.title = Format.tildePath(url)
            column.width = 380
            table.addTableColumn(column)
        }
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.documentView = table
        previous.target = self
        previous.action = #selector(previousChange)
        next.target = self
        next.action = #selector(nextChange)
        let done = NSButton(title: String(localized: "Done"), target: self, action: #selector(finish))
        done.keyEquivalent = "\r"
        let footer = NSStackView(views: [status, NSView(), previous, next, done])
        let external = toolControls()
        let content = NSStackView(views: [scroll, external, toolStatus, toolOutput, footer])
        content.orientation = .vertical
        content.edgeInsets = NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14)
        view = content
        preferredContentSize = NSSize(width: 840, height: 480)
        toolOutput.heightAnchor.constraint(equalToConstant: 80).isActive = true
        toolOutput.widthAnchor.constraint(equalTo: scroll.widthAnchor).isActive = true
        external.widthAnchor.constraint(equalTo: scroll.widthAnchor).isActive = true
        footer.widthAnchor.constraint(equalTo: scroll.widthAnchor).isActive = true
        scroll.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -28).isActive = true
        status.stringValue = String(localized: "Comparing…")
        updateButtons()
    }

    private func toolControls() -> NSStackView {
        tool.addItems(withObjectValues: FileComparisonTool.presets)
        tool.stringValue = preferences.defaults.string(forKey: "fileComparisonCommand") ?? FileComparisonTool.presets[0]
        tool.setAccessibilityLabel(String(localized: "Command"))
        let open = NSButton(title: String(localized: "Open With"), target: self, action: #selector(openWithTool))
        let test = NSButton(title: String(localized: "Test Comparison Tool"), target: self, action: #selector(testTool))
        (toolOutput.documentView as? NSTextView)?.isEditable = false
        toolOutput.isHidden = true
        toolStatus.isHidden = true
        return NSStackView(views: [tool, test, open])
    }

    @objc private func openWithTool() { runTool(left: pair.left, right: pair.right) }
    @objc private func testTool() {
        guard let left = Bundle.main.url(forResource: "left", withExtension: "txt", subdirectory: "FileComparison"),
              let right = Bundle.main.url(forResource: "right", withExtension: "txt", subdirectory: "FileComparison") else {
            showToolStatus(CocoaError(.fileReadNoSuchFile).localizedDescription)
            return
        }
        runTool(left: left, right: right)
    }

    private func runTool(left: URL, right: URL) {
        toolRequest?.cancel()
        toolOutput.isHidden = true
        toolStatus.isHidden = true
        do {
            let command = try FileComparisonTool(template: tool.stringValue, left: left, right: right)
            preferences.defaults.set(tool.stringValue, forKey: "fileComparisonCommand")
            toolRequest = Task { [weak self] in
                do {
                    let output = try await command.run()
                    guard let self, !Task.isCancelled else { return }
                    (toolOutput.documentView as? NSTextView)?.string = output
                    toolOutput.isHidden = output.isEmpty
                    showToolStatus(String(localized: "Done"))
                } catch {
                    if !Task.isCancelled { self?.showToolStatus(error.localizedDescription) }
                }
            }
        } catch { showToolStatus(error.localizedDescription) }
    }

    private func showToolStatus(_ text: String) {
        toolStatus.stringValue = text
        toolStatus.isHidden = false
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        let read = read, pair = pair
        request?.cancel()
        request = Task { [weak self] in
            do {
                let outcome = try await read(pair.left, pair.right)
                try Task.checkCancellation()
                let columns = await Self.columns(for: outcome)
                guard !Task.isCancelled else { return }
                self?.show(outcome, columns: columns)
            } catch {
                guard !Task.isCancelled else { return }
                self?.status.stringValue = error.localizedDescription
            }
        }
    }

    @concurrent private static func columns(for outcome: SelectedFileComparison.Outcome) async -> LineDiff.Columns {
        if case .text(let diff) = outcome { return LineDiff.Columns(diff.rows) }
        return LineDiff.Columns()
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        stop()
    }

    func stop() {
        request?.cancel()
        request = nil
        toolRequest?.cancel()
        toolRequest = nil
    }

    private func show(_ outcome: SelectedFileComparison.Outcome, columns: LineDiff.Columns) {
        rows = columns
        switch outcome {
        case .identical: status.stringValue = String(localized: "Both files have identical contents.")
        case .different: status.stringValue = String(localized: "The files have different contents.")
        case .text(let diff): status.attributedStringValue = DiffView.summary(added: diff.added, removed: diff.removed)
        }
        table.reloadData()
        if let row = rows.changes.first { select(row) }
        updateButtons()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.pairs.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard rows.pairs.indices.contains(row), let tableColumn else { return nil }
        let pair = rows.pairs[row]
        let label = tableView.makeView(withIdentifier: tableColumn.identifier, owner: self) as? NSTextField
            ?? NSTextField(labelWithString: "")
        label.identifier = tableColumn.identifier
        label.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        label.lineBreakMode = .byTruncatingTail
        if let count = pair.gap {
            label.stringValue = String(localized: "\(count) unchanged lines", comment: "plural")
            label.textColor = .secondaryLabelColor
        } else {
            let left = tableColumn === tableView.tableColumns.first
            let line = left ? pair.left : pair.right
            let number = left ? line?.oldNumber : line?.newNumber
            let marker = line?.kind == .added ? "+" : line?.kind == .removed ? "−" : " "
            label.stringValue = line.map { "\(number.map(String.init) ?? "")   \(marker) \($0.text)" } ?? ""
            label.textColor = line?.kind == .added ? .systemGreen : line?.kind == .removed ? .systemRed : .labelColor
        }
        return label
    }

    func tableViewSelectionDidChange(_ notification: Notification) { updateButtons() }

    private func updateButtons() {
        previous.isEnabled = rows.changes.first.map { $0 < table.selectedRow } ?? false
        next.isEnabled = rows.changes.last.map { $0 > table.selectedRow } ?? false
    }

    private func select(_ row: Int) {
        table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        table.scrollRowToVisible(row)
    }

    @objc private func previousChange() {
        if let row = rows.changes.last(where: { $0 < table.selectedRow }) { select(row) }
    }
    @objc private func nextChange() {
        if let row = rows.changes.first(where: { $0 > table.selectedRow }) { select(row) }
    }
    @objc private func finish() { dismiss(nil) }
}
