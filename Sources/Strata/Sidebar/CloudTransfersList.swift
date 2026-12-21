import AppKit
import StrataModel

/// The files iCloud is downloading and uploading, followed for as long as the list is open.
final class CloudTransfersList: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    private let transfers: CloudTransfers
    private(set) var files: [CloudTransfer] = []
    let table = NSTableView()
    let heading = NSTextField(labelWithString: "")
    let note = NSTextField(labelWithString: "")
    private let scroll = NSScrollView()
    private var height: NSLayoutConstraint?
    private var isListing = false
    private static let rowHeight: CGFloat = 46, rowsShown = 7

    init(transfers: CloudTransfers) {
        self.transfers = transfers
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { return nil }

    override func loadView() {
        let root = NSView()
        heading.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        note.font = .systemFont(ofSize: 11)
        note.textColor = .secondaryLabelColor
        table.addTableColumn(NSTableColumn(identifier: .init("file")))
        table.headerView = nil
        table.dataSource = self
        table.delegate = self
        table.rowHeight = Self.rowHeight
        table.style = .plain
        table.selectionHighlightStyle = .none
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.backgroundColor = .clear
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = table
        let stack = NSStackView(views: [heading, scroll, note])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        let height = scroll.heightAnchor.constraint(equalToConstant: 0)
        self.height = height
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 12),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -12),
            scroll.widthAnchor.constraint(equalToConstant: 340), height,
        ])
        view = root
        NotificationCenter.default.addObserver(self, selector: #selector(update), name: CloudTransfers.changed, object: transfers)
        update()
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        guard !isListing else { return }
        isListing = true
        transfers.beginListing()
        update()
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        guard isListing else { return }
        isListing = false
        transfers.endListing()
    }

    @objc func update() {
        heading.stringValue = Self.summary(transfers)
        let waiting = transfers.waiting
        note.stringValue = transfers.isSearching ? String(localized: "Searching…")
            : String(localized: "\(waiting) more waiting", comment: "plural")
        note.isHidden = waiting == 0
        let old = files
        files = transfers.files
        guard old.map(\.url) == files.map(\.url) else {
            table.reloadData()
            height?.constant = files.isEmpty ? 0 : table.rect(ofRow: min(files.count, Self.rowsShown) - 1).maxY
            scroll.isHidden = files.isEmpty
            return
        }
        for row in files.indices where old[row] != files[row] {
            (table.view(atColumn: 0, row: row, makeIfNecessary: false) as? CloudTransferCell)?.show(files[row])
        }
    }

    static func summary(_ transfers: CloudTransfers) -> String {
        let actions = [transfers.isDownloading ? String(localized: "Downloading", comment: "Cloud status of an item") : nil,
                       transfers.isUploading ? String(localized: "Uploading", comment: "Cloud status of an item") : nil]
        return (actions.compactMap { $0 } + [transfers.amount.text]).joined(separator: " · ")
    }

    func numberOfRows(in tableView: NSTableView) -> Int { files.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard files.indices.contains(row) else { return nil }
        let identifier = NSUserInterfaceItemIdentifier("file")
        let cell = tableView.makeView(withIdentifier: identifier, owner: nil) as? CloudTransferCell ?? CloudTransferCell()
        cell.identifier = identifier
        cell.show(files[row])
        cell.onStop = { [transfers] in transfers.stopDownload(of: $0) }
        return cell
    }
}

extension CloudTransfers.Amount {
    var text: String { String(localized: "\(Format.bytes(completed)) of \(Format.bytes(total))") }
}

final class CloudTransferCell: NSTableCellView {
    private let icon = NSImageView()
    let name = NSTextField(labelWithString: "")
    let detail = NSTextField(labelWithString: "")
    let bar = NSProgressIndicator()
    let stopButton = NSButton()
    var onStop: ((URL) -> Void)?
    private var url: URL?
    private var textBeforeButton: NSLayoutConstraint?

    init() {
        super.init(frame: .zero)
        name.lineBreakMode = .byTruncatingMiddle
        name.font = .systemFont(ofSize: 12)
        detail.lineBreakMode = .byTruncatingMiddle
        detail.font = .monospacedDigitSystemFont(ofSize: 10, weight: .regular)
        detail.textColor = .secondaryLabelColor
        icon.contentTintColor = .secondaryLabelColor
        bar.isIndeterminate = false
        bar.controlSize = .small
        bar.maxValue = 1
        let stop = String(localized: "Stop")
        stopButton.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: stop)
        stopButton.toolTip = stop
        stopButton.isBordered = false
        stopButton.contentTintColor = .secondaryLabelColor
        stopButton.target = self
        stopButton.action = #selector(stopClicked)
        for view in [icon, name, detail, bar, stopButton] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        for field in [name, detail] { field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal) }
        let textToEdge = bar.trailingAnchor.constraint(equalTo: trailingAnchor)
        textToEdge.priority = .defaultHigh
        textBeforeButton = bar.trailingAnchor.constraint(equalTo: stopButton.leadingAnchor, constant: -8)
        NSLayoutConstraint.activate([
            textToEdge,
            stopButton.trailingAnchor.constraint(equalTo: trailingAnchor),
            stopButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            stopButton.widthAnchor.constraint(equalToConstant: 20),
            stopButton.heightAnchor.constraint(equalToConstant: 20),
            icon.leadingAnchor.constraint(equalTo: leadingAnchor),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 18),
            name.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            name.trailingAnchor.constraint(equalTo: bar.trailingAnchor),
            name.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            bar.leadingAnchor.constraint(equalTo: name.leadingAnchor),
            bar.topAnchor.constraint(equalTo: name.bottomAnchor, constant: 1),
            detail.leadingAnchor.constraint(equalTo: name.leadingAnchor),
            detail.trailingAnchor.constraint(equalTo: bar.trailingAnchor),
            detail.topAnchor.constraint(equalTo: bar.bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { return nil }

    @objc private func stopClicked() {
        if let url { onStop?(url) }
    }

    func show(_ file: CloudTransfer) {
        url = file.url
        stopButton.isHidden = !file.canStop
        textBeforeButton?.isActive = file.canStop
        let action = file.isUpload ? String(localized: "Uploading", comment: "Cloud status of an item")
            : String(localized: "Downloading", comment: "Cloud status of an item")
        icon.image = NSImage(systemSymbolName: file.isUpload ? "arrow.up.circle" : "arrow.down.circle", accessibilityDescription: action)
        name.stringValue = file.url.lastPathComponent
        detail.stringValue = file.amount.text + " · " + file.url.deletingLastPathComponent().lastPathComponent
        bar.doubleValue = file.amount.fraction
        toolTip = Format.tildePath(file.url)
    }
}
