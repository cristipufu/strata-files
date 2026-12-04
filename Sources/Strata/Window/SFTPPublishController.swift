import AppKit

/// The sheet owns the scan and the subsequent confirmed publication for this exact pair of panes.
final class SFTPPublishController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    struct Pair: Equatable {
        let local: URL
        let folder: URL
        let server: RemoteServer
        let leftRevision: Int
        let rightRevision: Int
    }
    let pair: Pair
    private let files: RemoteFiles
    private let hidden: Bool
    private var task: Task<Void, Never>?
    private var preview: SFTPPublish?
    private let table = NSTableView()
    private let status = NSTextField(wrappingLabelWithString: "")
    private let publish = NSButton(title: String(localized: "Publish to Server"), target: nil, action: nil)

    init(pair: Pair, files: RemoteFiles, hidden: Bool) {
        self.pair = pair
        self.files = files
        self.hidden = hidden
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        let title = NSTextField(labelWithString: String(localized: "Publish to Server"))
        title.font = .preferredFont(forTextStyle: .title2)
        let route = NSTextField(wrappingLabelWithString: pair.local.path + " → " + (files.copies.displayPath(pair.folder) ?? pair.server.name))
        route.isSelectable = true
        for (id, name, width) in [("path", String(localized: "Name"), 410), ("action", String(localized: "Action"), 135)] {
            let column = NSTableColumn(identifier: .init(id))
            column.title = name
            column.width = CGFloat(width)
            table.addTableColumn(column)
        }
        table.delegate = self
        table.dataSource = self
        table.usesAlternatingRowBackgroundColors = true
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.documentView = table
        status.stringValue = String(localized: "Working…")
        publish.target = self
        publish.action = #selector(confirm)
        publish.isEnabled = false
        let close = NSButton(title: String(localized: "Close"), target: self, action: #selector(closeSheet))
        close.keyEquivalent = "\u{1b}"
        let buttons = NSStackView(views: [close, publish])
        let stack = NSStackView(views: [title, route, scroll, status, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 18, right: 20)
        view = stack
        preferredContentSize = NSSize(width: 650, height: 470)
        NSLayoutConstraint.activate([
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 260),
            status.widthAnchor.constraint(equalTo: scroll.widthAnchor),
            route.widthAnchor.constraint(equalTo: scroll.widthAnchor)
        ])
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        guard task == nil, preview == nil else { return }
        task = Task { [weak self, files, pair, hidden] in
            do {
                let plan = try await files.previewPublish(local: pair.local, folder: pair.folder, expected: pair.server, hidden: hidden)
                guard !Task.isCancelled, let self else { return }
                self.preview = plan
                self.table.reloadData()
                self.publish.isEnabled = plan.entries.contains { $0.action != .keep && $0.action != .skip }
                self.status.stringValue = String(localized: "Files only on the server are kept.")
            } catch {
                if !Task.isCancelled { self?.status.stringValue = RemoteFiles.message(for: error) }
            }
            self?.task = nil
        }
    }

    @objc private func confirm() {
        guard task == nil, let preview, publish.isEnabled else { return }
        publish.isEnabled = false
        status.stringValue = String(localized: "Uploading…")
        task = Task { [weak self, files, pair] in
            do {
                try await files.publish(preview, folder: pair.folder, expected: pair.server)
                if !Task.isCancelled { self?.status.stringValue = String(localized: "Done") }
            } catch {
                if !Task.isCancelled { self?.status.stringValue = RemoteFiles.message(for: error) }
            }
            self?.task = nil
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { preview?.entries.count ?? 0 }

    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        guard let column, let entries = preview?.entries, entries.indices.contains(row) else { return nil }
        let entry = entries[row]
        let label = tableView.makeView(withIdentifier: column.identifier, owner: self) as? NSTextField ?? NSTextField(labelWithString: "")
        label.identifier = column.identifier
        label.lineBreakMode = .byTruncatingMiddle
        if column.identifier.rawValue == "path" { label.stringValue = entry.path }
        else {
            label.stringValue = switch entry.action {
            case .createFolder: String(localized: "New Folder")
            case .upload: String(localized: "Copy")
            case .replace: String(localized: "Replace")
            case .keep: String(localized: "Unchanged")
            case .skip: String(localized: "Skip")
            }
        }
        label.toolTip = label.stringValue
        return label
    }

    @objc func closeSheet() {
        task?.cancel()
        dismiss(nil)
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        task?.cancel()
    }
}
