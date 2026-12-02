import AppKit

final class NearbyServersController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    private let browsing: any NearbyBrowsing
    private let picked: (NearbyServer.Endpoint) -> Void
    private let table = NSTableView()
    private let message = NSTextField(wrappingLabelWithString: "")
    private let choose = NSButton(title: String(localized: "Choose"), target: nil, action: nil)
    private var items: [NearbyServer] = []
    private var request: UUID?
    private var visible = false

    init(browsing: any NearbyBrowsing, picked: @escaping (NearbyServer.Endpoint) -> Void) {
        self.browsing = browsing
        self.picked = picked
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let column = NSTableColumn(identifier: .init("service"))
        column.title = String(localized: "Local Network Servers")
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.setAccessibilityLabel(column.title)
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(useSelection)
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        choose.target = self
        choose.action = #selector(useSelection)
        choose.isEnabled = false
        let cancel = NSButton(title: String(localized: "Cancel"), target: self, action: #selector(cancel))
        cancel.keyEquivalent = "\u{1b}"
        let buttons = NSStackView(views: [NSView(), cancel, choose])
        let content = NSStackView(views: [scroll, message, buttons])
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 8
        let (root, constraints) = SheetColumn.container(for: content, spanning: [scroll, message, buttons])
        NSLayoutConstraint.activate(constraints + [root.widthAnchor.constraint(equalToConstant: 440), scroll.heightAnchor.constraint(equalToConstant: 220)])
        view = root
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        visible = true
        message.stringValue = String(localized: "Searching…")
        browsing.start(update: { [weak self] in self?.apply($0) }, failed: { [weak self] error in
            guard let self, visible else { return }
            message.stringValue = error.localizedDescription
        })
    }

    override func viewWillDisappear() {
        visible = false
        request = nil
        browsing.stop()
        super.viewWillDisappear()
    }

    private var selection: NearbyServer? {
        items.indices.contains(table.selectedRow) ? items[table.selectedRow] : nil
    }

    private func apply(_ found: [NearbyServer]) {
        guard visible else { return }
        let prior = selection
        message.stringValue = found.isEmpty ? String(localized: "Searching…") : ""
        items = found
        table.reloadData()
        if let prior, let row = items.firstIndex(of: prior) {
            table.selectRowIndexes([row], byExtendingSelection: false)
        } else {
            table.deselectAll(nil)
        }
        choose.isEnabled = selection != nil && request == nil
    }

    func numberOfRows(in tableView: NSTableView) -> Int { items.count }
    func tableView(_ tableView: NSTableView, objectValueFor column: NSTableColumn?, row: Int) -> Any? {
        guard items.indices.contains(row) else { return nil }
        return "\(items[row].name) · \(items[row].type.label)"
    }

    func tableViewSelectionDidChange(_ notification: Notification) { choose.isEnabled = selection != nil && request == nil }

    @objc private func useSelection() {
        guard visible, request == nil, let selected = selection else { return }
        let token = UUID()
        request = token
        choose.isEnabled = false
        browsing.resolve(selected) { [weak self] result in
            guard let self, visible, request == token else { return }
            request = nil
            choose.isEnabled = selection != nil
            guard selection == selected else { return }
            switch result {
            case .success(let endpoint): dismiss(nil); picked(endpoint)
            case .failure(let error): message.stringValue = error.localizedDescription
            }
        }
    }

    @objc private func cancel() { dismiss(nil) }
    isolated deinit { browsing.stop() }
}
