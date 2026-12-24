import AppKit
import StrataModel

/// The sidebar owns the feeds. Only a visible popover observes their snapshots.
final class CloudTransfersList: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    private let transfers: CloudTransfers
    private(set) var files: [CloudTransfer] = []
    let table = NSTableView()
    let heading = NSTextField(labelWithString: "")
    let note = NSTextField(wrappingLabelWithString: String(localized: "Only activity reported for open iCloud folders is shown."))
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
        heading.lineBreakMode = .byTruncatingTail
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
            note.widthAnchor.constraint(equalTo: scroll.widthAnchor),
            heading.widthAnchor.constraint(lessThanOrEqualTo: scroll.widthAnchor),
        ])
        view = root
        update()
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        guard !isListing else { return }
        isListing = true
        NotificationCenter.default.addObserver(self, selector: #selector(update), name: CloudTransfers.changed, object: transfers)
        update()
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        guard isListing else { return }
        isListing = false
        NotificationCenter.default.removeObserver(self, name: CloudTransfers.changed, object: transfers)
    }

    @objc func update() {
        let snapshot = transfers.snapshot
        heading.stringValue = Self.summary(snapshot)
        let old = files
        files = snapshot.files
        guard old.map(\.id) == files.map(\.id) else {
            table.reloadData()
            height?.constant = files.isEmpty ? 0 : table.rect(ofRow: min(files.count, Self.rowsShown) - 1).maxY
            scroll.isHidden = files.isEmpty
            return
        }
        for row in files.indices where old[row] != files[row] {
            (table.view(atColumn: 0, row: row, makeIfNecessary: false) as? CloudTransferCell)?.show(files[row], drive: transfers.drive)
        }
    }

    static func summary(_ transfers: CloudTransfers.Snapshot) -> String {
        let actions = [transfers.isDownloading ? String(localized: "Downloading", comment: "Cloud status of an item") : nil,
                       transfers.isUploading ? String(localized: "Uploading", comment: "Cloud status of an item") : nil]
        return (actions + [transfers.amount?.text]).compactMap { $0 }.joined(separator: " · ")
    }

    func numberOfRows(in tableView: NSTableView) -> Int { files.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard files.indices.contains(row) else { return nil }
        let identifier = NSUserInterfaceItemIdentifier("file")
        let cell = tableView.makeView(withIdentifier: identifier, owner: nil) as? CloudTransferCell ?? CloudTransferCell()
        cell.identifier = identifier
        cell.show(files[row], drive: transfers.drive)
        return cell
    }
}

extension CloudTransfer.Amount {
    var text: String { String(localized: "\(Format.bytes(completed)) of \(Format.bytes(total))") }
}

final class CloudTransferCell: NSTableCellView {
    private let icon = NSImageView()
    let name = NSTextField(labelWithString: "")
    let detail = NSTextField(labelWithString: "")
    let bar = NSProgressIndicator()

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
        for view in [icon, name, detail, bar] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        for field in [name, detail] { field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal) }
        NSLayoutConstraint.activate([
            bar.trailingAnchor.constraint(equalTo: trailingAnchor),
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

    func show(_ file: CloudTransfer, drive: URL) {
        let action = file.isUpload ? String(localized: "Uploading", comment: "Cloud status of an item")
            : String(localized: "Downloading", comment: "Cloud status of an item")
        icon.image = NSImage(systemSymbolName: file.isUpload ? "arrow.up.circle" : "arrow.down.circle", accessibilityDescription: action)
        let driveName = String(localized: "iCloud Drive", comment: "The iCloud Drive folder")
        let root = file.url.fileViewKey == drive.fileViewKey
        name.stringValue = root ? driveName : file.url.lastPathComponent
        let folder = file.url.deletingLastPathComponent()
        let location = folder.fileViewKey == drive.fileViewKey ? driveName : folder.lastPathComponent
        detail.stringValue = [file.amount?.text ?? action, root ? nil : location].compactMap { $0 }.joined(separator: " · ")
        bar.isHidden = file.amount == nil
        bar.doubleValue = file.amount?.fraction ?? 0
        toolTip = Format.tildePath(file.url)
    }
}
