import AppKit

/// The manager shows the originating environment's saved definitions. Native sheets retain the chosen definition.
final class ConnectionsController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    private let remote: RemoteServices
    private let makeEditor: (SavedConnection?) -> ConnectToServerController?
    private let open: (SavedConnection) -> Void
    private let table = NSTableView()
    private var connections: [SavedConnection] = []
    private let connect = NSButton(title: String(localized: "Connect"), target: nil, action: nil)
    private let edit = NSButton(title: String(localized: "Edit…"), target: nil, action: nil)
    private let remove = NSButton(title: String(localized: "Remove"), target: nil, action: nil)

    init(remote: RemoteServices, editor: @escaping (SavedConnection?) -> ConnectToServerController?, open: @escaping (SavedConnection) -> Void) {
        self.remote = remote
        self.makeEditor = editor
        self.open = open
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func loadView() {
        let name = NSTableColumn(identifier: .init("name"))
        name.title = String(localized: "Name")
        name.width = 160
        let address = NSTableColumn(identifier: .init("address"))
        address.title = String(localized: "Server address")
        address.width = 330
        table.addTableColumn(name)
        table.addTableColumn(address)
        table.delegate = self
        table.dataSource = self
        table.target = self
        table.doubleAction = #selector(connectSelected)
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.documentView = table
        for (button, action) in [(connect, #selector(connectSelected)), (edit, #selector(editSelected)),
                                 (remove, #selector(removeSelected))] {
            button.target = self
            button.action = action
        }
        let add = NSButton(title: String(localized: "Add"), target: self, action: #selector(addServer))
        let done = NSButton(title: String(localized: "Done"), target: self, action: #selector(finish))
        done.keyEquivalent = "\r"
        let buttons = NSStackView(views: [add, edit, remove, NSView(), connect, done])
        let content = NSStackView(views: [scroll, buttons])
        content.orientation = .vertical
        content.edgeInsets = NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14)
        view = content
        preferredContentSize = NSSize(width: 560, height: 330)
        scroll.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -28).isActive = true
        buttons.widthAnchor.constraint(equalTo: scroll.widthAnchor).isActive = true
        remote.notifications.addObserver(self, selector: #selector(reload), name: .remoteServersChanged, object: remote.servers)
        remote.notifications.addObserver(self, selector: #selector(reload), name: .networkSharesChanged, object: remote.shares)
        reload()
    }

    @objc private func reload() {
        let id = listedSelection?.id
        connections = remote.servers.all.map(SavedConnection.server) + remote.shares.all.map(SavedConnection.share)
        table.deselectAll(nil)
        table.reloadData()
        if let id, let row = connections.firstIndex(where: { $0.id == id }) {
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
        updateButtons()
    }

    private var listedSelection: SavedConnection? {
        connections.indices.contains(table.selectedRow) ? connections[table.selectedRow] : nil
    }
    private var selection: SavedConnection? {
        guard let listed = listedSelection, listed.isCurrent(in: remote) else { return nil }
        return listed
    }

    func numberOfRows(in tableView: NSTableView) -> Int { connections.count }

    func tableView(_ tableView: NSTableView, objectValueFor column: NSTableColumn?, row: Int) -> Any? {
        guard connections.indices.contains(row) else { return nil }
        return column?.identifier.rawValue == "name" ? connections[row].name : connections[row].address
    }

    func tableViewSelectionDidChange(_ notification: Notification) { updateButtons() }

    private func updateButtons() {
        for button in [edit, connect, remove] { button.isEnabled = listedSelection != nil }
    }

    @objc private func addServer() { if let editor = makeEditor(nil) { presentAsSheet(editor) } }
    @objc private func editSelected() {
        if let selection, let editor = makeEditor(selection) { presentAsSheet(editor) }
    }
    @objc private func removeSelected() {
        if let selection, let window = view.window { Self.confirmRemoval(of: selection, in: window, remote: remote) }
    }
    @objc private func connectSelected() {
        guard let selection else { return }
        dismiss(nil)
        open(selection)
    }
    @objc private func finish() { dismiss(nil) }

    static func confirmRemoval(of connection: SavedConnection, in window: NSWindow, remote: RemoteServices) {
        guard connection.isCurrent(in: remote) else { return }
        let alert = NSAlert()
        alert.messageText = String(localized: "Remove “\(connection.name)” from Strata Files?", comment: "A saved server's name")
        alert.informativeText = connection.server?.kind.isObjectStorage == true
            ? String(localized: "Its secret key is deleted from your keychain. Nothing in the bucket changes.")
            : String(localized: "Nothing on the server changes.")
        alert.addButton(withTitle: String(localized: "Remove", comment: "Alert button: forget the saved server"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.beginSheetModal(for: window) { response in
            guard response == .alertFirstButtonReturn, connection.isCurrent(in: remote) else { return }
            switch connection {
            case .server(let server): remote.remove(server)
            case .share(let share): remote.shares.forget(share)
            }
        }
    }
}
