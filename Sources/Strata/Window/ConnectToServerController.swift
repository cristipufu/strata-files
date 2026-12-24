import AppKit

/// Go ▸ Connect to Server…: a network share (SMB, AFP, NFS, WebDAV: macOS mounts it and asks for the login itself), an
/// SFTP server (through your Mac's own ssh: your ~/.ssh/config, keys and agent; a password is asked when needed), or an
/// S3 bucket (its secret key goes in your keychain). A server that connects is saved to the sidebar's Servers.
final class ConnectToServerController: NSViewController, NSComboBoxDelegate, NSControlTextEditingDelegate {
    typealias Kind = ServerConnectionSettings.Kind
    private let settings: ServerConnectionSettings

    /// Called with where the share is mounted.
    var onConnected: ((URL) -> Void)?
    /// Called with an SFTP server or bucket once it's connected and saved.
    var onServer: ((RemoteServer) -> Void)?

    /// Editing a saved server: its form, filled in; the kind can't change.
    private let editing: SavedConnection?
    private let shares: NetworkShareStore
    private var kind: Kind

    private let kindPicker = NSSegmentedControl()
    private let address = NSComboBox()
    private let hint = NSTextField(wrappingLabelWithString: "")
    private let nearby = NSButton(title: String(localized: "Local Network Servers"), target: nil, action: nil)
    private let clearRecents = NSButton(title: String(localized: "Clear Recents", comment: "Button: forget the recently used server addresses"), target: nil, action: nil)
    /// Network Share, SFTP, FTP and WebDAV share one form; `showKind` shows the rows each one uses.
    private let serverForm = NSGridView()
    private let profileName = NSTextField()
    private let startFolder = NSTextField()
    private let ftpProtection = NSPopUpButton()
    private let ftpPassword = NSSecureTextField()
    private let serverUser = NSTextField()
    private let cloudForm = NSGridView()
    private let cloudBucketLabel = NSTextField(labelWithString: "")
    private let cloudSecretLabel = NSTextField(labelWithString: "")
    private var showsCloudForm: Bool { kind == .azure || kind == .googleStorage }
    private let cloudName = NSTextField()
    private let cloudBucket = NSTextField()
    private let cloudSecret = NSSecureTextField()
    private let s3Form = NSGridView()
    private let s3Name = NSTextField()
    private let s3Bucket = NSTextField()
    private let s3Region = NSTextField()
    private let s3Endpoint = NSTextField()
    private let s3KeyID = NSTextField()
    private let s3Secret = NSSecureTextField()
    private let s3PathStyle = NSButton(checkboxWithTitle: String(localized: "Path-style addresses (MinIO and most S3-compatible services)"), target: nil, action: nil)
    private let message = NSTextField(wrappingLabelWithString: "")
    private let spinner = NSProgressIndicator()
    private let connectButton = NSButton(title: String(localized: "Connect", comment: "Button: connect to the server"), target: nil, action: nil)
    private let cancelButton = NSButton(title: String(localized: "Cancel"), target: nil, action: nil)
    private let mounts: ServerMountSession
    private let connections: RemoteConnections
    /// The Host names in ~/.ssh/config, once read.
    private var hosts: [String] = []
    private(set) var readingHosts: Task<Void, Never>?
    private var connection: RemoteConnectionRequest?
    private(set) var connecting: Task<Void, Never>?

    init(editing profile: SavedConnection? = nil, settings: ServerConnectionSettings, shares: NetworkShareStore, mounts: ServerMountSession,
         connections: RemoteConnections, sshHosts: @escaping @Sendable () async -> [String] = ConnectToServerController.sshConfigHosts) {
        self.connections = connections
        self.shares = shares
        self.mounts = mounts
        self.settings = settings
        editing = profile
        kind = profile?.kind ?? settings.kind
        super.init(nibName: nil, bundle: nil)
        readingHosts = Task { [weak self] in
            let found = await sshHosts()
            guard let self, !Task.isCancelled else { return }
            hosts = found
            readingHosts = nil
            if isViewLoaded, kind == .sftp { addHosts() }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    isolated deinit { mounts.cancel(); connection?.cancel(); connecting?.cancel(); readingHosts?.cancel() }

    override func loadView() {
        let title = NSTextField(labelWithString: editing.map {
            String(localized: "Edit “\($0.name)”", comment: "Sheet title: editing a saved server")
        } ?? String(localized: "Connect to Server"))
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        title.lineBreakMode = .byTruncatingMiddle
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        setUpKindPicker()
        setUpAddress()
        buildServerForm()
        buildS3Form()
        for field in [cloudName, cloudBucket, cloudSecret] { field.delegate = self }
        cloudName.placeholderString = String(localized: "Optional")
        cloudForm.addRow(with: [label(String(localized: "Name")), cloudName])
        cloudForm.addRow(with: [cloudBucketLabel, cloudBucket])
        cloudForm.addRow(with: [cloudSecretLabel, cloudSecret])
        cloudForm.column(at: 0).xPlacement = .trailing
        cloudForm.rowSpacing = 6
        cloudForm.columnSpacing = 8
        ftpProtection.addItems(withTitles: ["FTPS · AUTH TLS (21)", "FTPS · TLS (990)", String(localized: "FTP without encryption")])
        ftpProtection.target = self
        ftpProtection.action = #selector(ftpProtectionChanged)
        let footer = footer()

        let stack = NSStackView(views: [title, kindPicker, address, serverForm, s3Form, cloudForm, hint, message, footer])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.setCustomSpacing(14, after: title)
        stack.setCustomSpacing(14, after: kindPicker)
        stack.setCustomSpacing(16, after: message)
        let (container, constraints) = SheetColumn.container(for: stack, spanning: [address, serverForm, s3Form, cloudForm, hint, message, footer])
        // The sheet asks for its fitting size before AppKit has laid out the wrapped text.
        let width: CGFloat = 600
        let rowWidth = width - stack.edgeInsets.left - stack.edgeInsets.right
        hint.preferredMaxLayoutWidth = rowWidth
        message.preferredMaxLayoutWidth = rowWidth
        NSLayoutConstraint.activate(constraints + [container.widthAnchor.constraint(equalToConstant: width)])
        view = container
        showKind()
        if let server = editing?.server { fill(server) }
        if let share = editing?.share {
            address.stringValue = share.address.string
            profileName.stringValue = share.customName ?? ""
        }
        ThemeStyle.refresh(container)
    }

    /// Network Share, SFTP or S3; not offered while editing a saved server.
    private func setUpKindPicker() {
        kindPicker.segmentCount = 7
        kindPicker.setLabel("WebDAV", forSegment: Kind.webdav.rawValue)
        kindPicker.setLabel("GCS", forSegment: Kind.googleStorage.rawValue)
        kindPicker.setLabel("Azure Blob", forSegment: Kind.azure.rawValue)
        kindPicker.setLabel(String(localized: "Network Share", comment: "Connect to Server: SMB, AFP, NFS or WebDAV"), forSegment: 0)
        kindPicker.setLabel("SFTP", forSegment: 1)
        kindPicker.setLabel("S3", forSegment: 2)
        kindPicker.setLabel("FTP(S)", forSegment: Kind.ftp.rawValue)
        kindPicker.trackingMode = .selectOne
        // Seven kinds: the small size keeps every label, in every language, inside the sheet beside its buttons.
        kindPicker.controlSize = .small
        kindPicker.font = .systemFont(ofSize: NSFont.systemFontSize(for: .small))
        kindPicker.segmentDistribution = .fit
        kindPicker.selectedSegment = kind.rawValue
        kindPicker.target = self
        kindPicker.action = #selector(kindChanged(_:))
        kindPicker.isHidden = editing != nil
    }

    private func setUpAddress() {
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .secondaryLabelColor
        address.completes = true
        address.numberOfVisibleItems = 10
        address.delegate = self
        address.setAccessibilityLabel(String(localized: "Server address"))
    }

    /// The message line's style, then Clear Recents, the spinner, Cancel and Connect (Save while editing).
    private func footer() -> NSStackView {
        message.font = .systemFont(ofSize: 11)
        message.textColor = .systemRed
        message.isHidden = true
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        cancelButton.target = self
        cancelButton.action = #selector(cancel(_:))
        cancelButton.keyEquivalent = "\u{1b}"
        connectButton.target = self
        connectButton.action = #selector(connect(_:))
        connectButton.keyEquivalent = "\r"
        if editing != nil { connectButton.title = String(localized: "Save", comment: "Button: save the edited server") }
        clearRecents.target = self
        clearRecents.action = #selector(clearRecents(_:))
        clearRecents.bezelStyle = .accessoryBarAction
        clearRecents.controlSize = .small
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        nearby.target = self
        nearby.action = #selector(browseNearby)
        nearby.controlSize = .small
        nearby.isHidden = editing != nil
        let footer = NSStackView(views: [nearby, clearRecents, spacer, spinner, cancelButton, connectButton])
        footer.spacing = 8
        return footer
    }

    private func label(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.alignment = .right
        return label
    }

    private func buildServerForm() {
        profileName.placeholderString = String(localized: "Optional")
        serverUser.placeholderString = String(localized: "Optional")
        let rows: [(NSControl, String)] = [
            (profileName, String(localized: "Name")),
            (ftpProtection, String(localized: "Connection")),
            (serverUser, String(localized: "User", comment: "Field: the login name a server asks for")),
            (ftpPassword, String(localized: "Password")),
            (startFolder, String(localized: "Start folder"))
        ]
        for (field, name) in rows {
            (field as? NSTextField)?.delegate = self
            field.setAccessibilityLabel(name)
            serverForm.addRow(with: [label(name), field])
        }
        serverForm.column(at: 0).xPlacement = .trailing
        serverForm.rowAlignment = .firstBaseline
    }

    private func buildS3Form() {
        s3Name.placeholderString = String(localized: "Optional", comment: "Placeholder: a field that can stay empty")
        s3Bucket.placeholderString = String(localized: "All buckets")
        s3Region.placeholderString = "us-east-1"
        s3Endpoint.placeholderString = String(localized: "Amazon S3 for the region", comment: "Placeholder: the endpoint field left empty means AWS")
        s3KeyID.placeholderString = "AKIA…"
        s3Secret.placeholderString = editing == nil ? "" : String(localized: "Unchanged", comment: "Placeholder: the secret key stays as saved")
        for field in [s3Name, s3Bucket, s3Region, s3Endpoint, s3KeyID, s3Secret] { field.delegate = self }
        s3Form.addRow(with: [label(String(localized: "Name", comment: "Field: what the sidebar calls the bucket")), s3Name])
        s3Form.addRow(with: [label(String(localized: "Bucket", comment: "Field: an S3 bucket's name")), s3Bucket])
        s3Form.addRow(with: [label(String(localized: "Region", comment: "Field: an S3 region, like us-east-1")), s3Region])
        s3Form.addRow(with: [label(String(localized: "Endpoint", comment: "Field: the S3 service's host name")), s3Endpoint])
        s3Form.addRow(with: [label(String(localized: "Access Key ID", comment: "Field: the S3 access key's ID")), s3KeyID])
        s3Form.addRow(with: [label(String(localized: "Secret Key", comment: "Field: the S3 secret access key")), s3Secret])
        s3Form.addRow(with: [NSGridCell.emptyContentView, s3PathStyle])
        s3Form.column(at: 0).xPlacement = .trailing
        s3Form.rowSpacing = 6
        s3Form.columnSpacing = 8
    }

    private func fill(_ server: RemoteServer) {
        switch server.kind {
        case .webdav:
            ftpPassword.placeholderString = server.needsPassword ? String(localized: "Unchanged") : ""
            var login = server
            login.user = nil
            login.path = nil
            address.stringValue = login.address
            serverUser.stringValue = server.user ?? ""
            profileName.stringValue = server.name
            startFolder.stringValue = server.path ?? ""
        case .sftp, .ftp:
            if let protection = server.ftpProtection, let index = RemoteServer.FTPProtection.allCases.firstIndex(of: protection) {
                ftpProtection.selectItem(at: index)
                ftpPassword.placeholderString = String(localized: "Unchanged")
            }
            var login = server
            login.user = nil
            login.path = nil
            address.stringValue = login.address
            serverUser.stringValue = server.user ?? ""
            profileName.stringValue = server.name
            startFolder.stringValue = server.path ?? ""
        case .azure, .googleStorage:
            cloudName.stringValue = server.name
            cloudBucket.stringValue = server.bucket ?? ""
            cloudSecret.placeholderString = String(localized: "Unchanged")
        case .s3:
            s3Name.stringValue = server.name
            s3Bucket.stringValue = server.bucket ?? ""
            s3Region.stringValue = server.region ?? ""
            let formattedHost = server.host.contains(":") && server.port != nil ? "[\(server.host)]" : server.host
            s3Endpoint.stringValue = server.host == Self.awsEndpoint(server.region ?? "") ? "" : formattedHost + (server.port.map { ":\($0)" } ?? "")
            s3KeyID.stringValue = server.accessKeyID ?? ""
            s3PathStyle.state = server.pathStyle == true ? .on : .off
        }
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        focusFirstField()
    }

    @objc private func browseNearby() {
        guard editing == nil, !mounts.isConnecting, connecting == nil, view.window?.attachedSheet == nil else { return }
        let controller = NearbyServersController(browsing: BonjourServers()) { [weak self] endpoint in
            guard let self, viewIfLoaded?.window != nil else { return }
            kind = endpoint.kind
            settings.kind = kind
            kindPicker.selectedSegment = kind.rawValue
            showKind()
            address.stringValue = endpoint.address
            profileName.stringValue = endpoint.name
            startFolder.stringValue = ""
            serverUser.stringValue = ""
            ftpPassword.stringValue = ""
            if let mode = endpoint.protection, let index = RemoteServer.FTPProtection.allCases.firstIndex(of: mode) {
                ftpProtection.selectItem(at: index)
            }
        }
        presentAsSheet(controller)
    }

    private func focusFirstField() {
        if showsCloudForm { view.window?.makeFirstResponder(cloudBucket); return }
        if kind == .s3 {
            view.window?.makeFirstResponder(editing == nil ? s3Bucket : s3Secret)
        } else {
            view.window?.makeFirstResponder(address)
            address.currentEditor()?.selectAll(nil)
        }
    }

    @objc private func kindChanged(_ sender: NSSegmentedControl) {
        guard editing == nil, !mounts.isConnecting, connecting == nil else { return }
        let next = Kind(rawValue: sender.selectedSegment) ?? .share
        if next != kind {
            cloudSecret.stringValue = ""
            profileName.stringValue = ""
        }
        kind = next
        settings.kind = kind
        message.isHidden = true
        showKind()
        focusFirstField()
    }

    private func showKind() {
        cloudForm.isHidden = !showsCloudForm
        address.isHidden = kind == .s3 || showsCloudForm
        serverForm.isHidden = ![.share, .sftp, .ftp, .webdav].contains(kind)
        serverForm.cell(for: ftpProtection)?.row?.isHidden = kind != .ftp
        serverForm.cell(for: serverUser)?.row?.isHidden = kind == .share
        // SFTP logs in with keys and the agent, and ssh asks for a password itself when one is needed.
        serverForm.cell(for: ftpPassword)?.row?.isHidden = kind != .ftp && kind != .webdav
        serverForm.cell(for: startFolder)?.row?.isHidden = kind == .share
        startFolder.placeholderString = kind == .webdav ? "/dav" : "/srv/project"
        s3Form.isHidden = kind != .s3
        address.removeAllItems()
        switch kind {
        case .share:
            hint.stringValue = String(localized: "smb://server/share, afp://, nfs:// or a WebDAV https:// address. A server name alone connects with SMB.")
            address.placeholderString = "smb://server/share"
            address.addItems(withObjectValues: settings.recents)
            if editing == nil { address.stringValue = settings.recents.first ?? "" }
            clearRecents.isHidden = editing != nil || settings.recents.isEmpty
        case .sftp:
            hint.stringValue = String(localized: "user@host, a Host from ~/.ssh/config, or sftp://user@host:port/folder. Your SSH keys and agent log in; a password is asked for when one is needed.")
            address.placeholderString = "deploy@example.com"
            address.addItems(withObjectValues: connections.savedServers.filter { $0.kind == .sftp }.map(\.address))
            addHosts()
            if editing == nil { address.stringValue = "" }
            clearRecents.isHidden = true
        case .ftp:
            hint.stringValue = ""
            address.placeholderString = "user@server"
            address.addItems(withObjectValues: connections.savedServers.filter { $0.kind == .ftp }.map(\.address))
            if editing == nil { address.stringValue = "" }
            clearRecents.isHidden = true
        case .webdav:
            hint.stringValue = String(localized: "A WebDAV address, like https://user@server/dav/. Strata Files lists folders itself, much faster than mounting the share, and streams videos.")
            address.placeholderString = "https://user@server/dav/"
            address.addItems(withObjectValues: connections.savedServers.filter { $0.kind == .webdav }.map(\.address))
            if editing == nil { address.stringValue = "" }
            clearRecents.isHidden = true
        case .googleStorage:
            cloudBucket.placeholderString = String(localized: "All buckets")
            cloudBucketLabel.stringValue = String(localized: "Bucket")
            cloudSecretLabel.stringValue = String(localized: "Service Account JSON")
            hint.stringValue = "Google Cloud Storage"
            clearRecents.isHidden = true
        case .azure:
            cloudBucket.placeholderString = String(localized: "All containers")
            cloudBucketLabel.stringValue = String(localized: "Container")
            cloudSecretLabel.stringValue = String(localized: "Connection String")
            hint.stringValue = "DefaultEndpointsProtocol=https;AccountName=…;AccountKey=…;EndpointSuffix=core.windows.net"
            clearRecents.isHidden = true
        case .s3:
            hint.stringValue = String(localized: "Amazon S3, or an S3-compatible service with its endpoint (Cloudflare R2, Backblaze B2, Wasabi, MinIO…). The secret key is kept in your keychain.")
            clearRecents.isHidden = true
        }
        view.window?.layoutIfNeeded()
    }

    /// The Host names offered after the saved servers, once they're read.
    private func addHosts() {
        let listed = Set(address.objectValues.compactMap { $0 as? String })
        address.addItems(withObjectValues: hosts.filter { !listed.contains($0) })
    }

    /// The Host names in ~/.ssh/config (not patterns), for picking.
    @concurrent private static func sshConfigHosts() async -> [String] {
        let file = FileManager.default.homeDirectoryForCurrentUser.appending(path: ".ssh/config")
        guard let text = try? String(contentsOf: file, encoding: .utf8), text.utf8.count < 1 << 20 else { return [] }
        var hosts: [String] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "=" }).map(String.init)
            guard parts.count >= 2, parts[0].lowercased() == "host" else { continue }
            for host in parts.dropFirst() where !host.contains("*") && !host.contains("?") && !host.hasPrefix("!")
                && RemoteServer.isValidHost(host) && !hosts.contains(host) {
                hosts.append(host)
            }
        }
        return hosts
    }

    private static func awsEndpoint(_ region: String) -> String {
        "s3.\(region).amazonaws.com"
    }

    func controlTextDidChange(_ notification: Notification) {
        message.isHidden = true
    }

    // MARK: - Connecting

    @objc private func connect(_ sender: Any?) {
        guard connectButton.isEnabled, !mounts.isConnecting, connecting == nil else { return }
        switch kind {
        case .share: connectShare()
        case .ftp: connectFTP()
        case .webdav: connectWebDAV()
        case .sftp: connectSFTP()
        case .s3: connectS3()
        case .azure, .googleStorage: connectCloud()
        }
    }

    private func connectShare() {
        let url: URL
        switch ServerConnection.url(from: address.stringValue) {
        case .success(let parsed): url = parsed
        case .failure(let problem): return show(problem.message)
        }
        // A WebDAV address goes to Strata's own WebDAV client: macOS's mounted webdavfs asks the server again for every
        // file it shows, so a folder can take minutes. The address moves to the WebDAV form, which asks for the password.
        if let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme), editing == nil {
            let typed = address.stringValue
            kind = .webdav
            settings.kind = kind
            kindPicker.selectedSegment = kind.rawValue
            showKind()
            address.stringValue = typed
            view.window?.makeFirstResponder(ftpPassword)
            return show(String(localized: "Enter the server password."))
        }
        guard let requested = ShareAddress(url) else { return show(String(localized: "That isn’t a server address.")) }
        do {
            let save = try shares.prepare(requested, name: profileName.stringValue, editing: editing?.share)
            // Renaming a saved connection should work while the server is offline.
            if editing?.share?.address.url == url {
                setBusy(true)
                defer { setBusy(false) }
                try save.finish()
                dismiss(nil)
                return
            }
            setBusy(true)
            mounts.connect(url) { [weak self] result in self?.finishShare(result, save: save) }
        } catch { return show(RemoteFiles.message(for: error)) }
    }

    private func finishShare(_ result: ServerMounter.Outcome, save: NetworkShareStore.Save) {
        // Saving posts synchronously. An observer can remove or change this profile before we return.
        defer { setBusy(false) }
        guard let result else { return }
        do {
            let mounted = try result.get()
            let saved = try save.finish(mounted.address)
            guard shares.all.contains(saved) else { throw RemoteError.unknownServer }
            settings.remember(saved.address.url)
            dismiss(nil)
            if shares.all.contains(saved) { onConnected?(mounted.folder) }
        } catch let problem as ServerConnection.Problem {
            show(problem.message)
        } catch {
            show(RemoteFiles.message(for: error))
        }
    }

    @objc private func ftpProtectionChanged() {
        ftpPassword.stringValue = ""
        ftpPassword.placeholderString = ""
    }

    private func connectFTP() {
        let protections = RemoteServer.FTPProtection.allCases
        guard protections.indices.contains(ftpProtection.indexOfSelectedItem) else { return }
        do {
            let server = try RemoteServer.ftpProfile(address: address.stringValue, protection: protections[ftpProtection.indexOfSelectedItem],
                                                    name: profileName.stringValue, start: startFolder.stringValue, user: serverUser.stringValue,
                                                    editing: editing?.server, saved: connections.savedServers)
            tryConnecting(server, secret: ftpPassword.stringValue.isEmpty ? nil : ftpPassword.stringValue)
        } catch let problem as RemoteServer.Problem { show(problem.message) }
        catch { show(error.localizedDescription) }
    }

    private func connectWebDAV() {
        do {
            let server = try RemoteServer.webdavProfile(address: address.stringValue, name: profileName.stringValue,
                                                       editing: editing?.server, saved: connections.savedServers,
                                                       user: serverUser.stringValue, startFolder: startFolder.stringValue,
                                                       password: ftpPassword.stringValue)
            tryConnecting(server, secret: ftpPassword.stringValue.isEmpty ? nil : ftpPassword.stringValue)
        } catch let problem as RemoteServer.Problem { show(problem.message) }
        catch { show(error.localizedDescription) }
    }

    private func connectSFTP() {
        do {
            let server = try RemoteServer.sftpProfile(address: address.stringValue, name: profileName.stringValue,
                                                      startFolder: startFolder.stringValue, user: serverUser.stringValue, editing: editing?.server,
                                                      saved: connections.savedServers)
            tryConnecting(server)
        } catch let problem as RemoteServer.Problem {
            show(problem.message)
        } catch { show(error.localizedDescription) }
    }

    private func connectCloud() {
        let provider: RemoteServer.Kind = kind == .azure ? .azure : .googleStorage
        let secret = cloudSecret.stringValue
        let bucket = cloudBucket.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = cloudName.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        var profile: RemoteServer
        if let editing = editing?.server, editing.kind == provider, secret.isEmpty {
            profile = editing
        } else if provider == .googleStorage {
            do {
                let credentials = try GoogleStorageCredentials(json: secret)
                profile = RemoteServer(id: editing?.server?.id ?? UUID().uuidString, kind: provider, name: name,
                                       host: "storage.googleapis.com", accessKeyID: credentials.email)
                profile.googleProject = credentials.project
            } catch { return show(RemoteServer.Problem.accessKey.message) }
        } else {
            do {
                let credentials = try AzureBlobCredentials(connectionString: secret)
                guard let host = credentials.endpoint.host else { return show(RemoteServer.Problem.host.message) }
                profile = RemoteServer(id: editing?.server?.id ?? UUID().uuidString, kind: .azure, name: name, host: host,
                                       port: credentials.endpoint.port, accessKeyID: credentials.account)
            } catch { return show(RemoteServer.Problem.accessKey.message) }
        }
        let accountName = profile.googleProject ?? profile.accessKeyID ?? profile.host
        profile.name = name.isEmpty ? (bucket.isEmpty ? accountName : bucket) : name
        profile.bucket = bucket
        if let problem = profile.validate() { return show(problem.message) }
        tryConnecting(profile, secret: secret.isEmpty ? nil : secret)
    }

    private func connectS3() {
        let bucket = s3Bucket.stringValue.trimmingCharacters(in: .whitespaces).lowercased()
        let region = s3Region.stringValue.trimmingCharacters(in: .whitespaces).lowercased()
        var endpoint = s3Endpoint.stringValue.trimmingCharacters(in: .whitespaces)
        for prefix in ["https://", "http://"] where endpoint.lowercased().hasPrefix(prefix) { endpoint = String(endpoint.dropFirst(prefix.count)) }
        while endpoint.hasSuffix("/") { endpoint.removeLast() }
        var port: Int?
        if endpoint.hasPrefix("["), let close = endpoint.firstIndex(of: "]") {
            let afterBracket = endpoint[endpoint.index(after: close)...]
            if afterBracket.hasPrefix(":") {
                port = Int(afterBracket.dropFirst()) ?? -1
                endpoint = String(endpoint[endpoint.index(after: endpoint.startIndex)..<close])
            } else if afterBracket.isEmpty {
                endpoint = String(endpoint[endpoint.index(after: endpoint.startIndex)..<close])
            }
        } else if let colon = endpoint.lastIndex(of: ":"), endpoint.firstIndex(of: ":") == colon {
            port = Int(endpoint[endpoint.index(after: colon)...]) ?? -1
            endpoint = String(endpoint[..<colon])
        }
        let host = endpoint.isEmpty ? Self.awsEndpoint(region) : endpoint
        let name = s3Name.stringValue.trimmingCharacters(in: .whitespaces)
        let server = RemoteServer(id: editing?.server?.id ?? UUID().uuidString, kind: .s3, name: name.isEmpty ? (bucket.isEmpty ? host : bucket) : name, host: host,
                                  port: port, bucket: bucket, region: region,
                                  accessKeyID: s3KeyID.stringValue.trimmingCharacters(in: .whitespaces),
                                  pathStyle: s3PathStyle.state == .on)
        if let problem = server.validate() { return show(problem.message) }
        let secret = s3Secret.stringValue
        if secret.isEmpty, editing == nil {
            return show(String(localized: "Type the secret key that goes with the access key ID."))
        }
        tryConnecting(server, secret: secret.isEmpty ? nil : secret)
    }

    /// The service owns verification and publication. The sheet accepts only its current request's result.
    private func tryConnecting(_ server: RemoteServer, secret: String? = nil) {
        if let editing = editing?.server, !connections.savedServers.contains(editing) {
            return show(RemoteFiles.message(for: RemoteError.unknownServer))
        }
        let request = connections.connect(server, secret: secret)
        connection = request
        setBusy(true)
        connecting = Task { [weak self] in
            let result: Result<RemoteServer, Error>
            do { result = .success(try await request.value) }
            catch { result = .failure(error) }
            guard let self, connection?.id == request.id else { return }
            connection = nil
            connecting = nil
            setBusy(false)
            guard !request.isCancelled else { return }
            switch result {
            case .success(let saved):
                dismiss(nil)
                onServer?(saved)
            case .failure(let error):
                if server.browsesBuckets, case S3Error.service(status: 403, code: let code, message: _) = error, code != "Google OAuth" {
                    show(String(localized: "Listing was denied. Enter a bucket or container name to connect directly."))
                } else if !(error is CancellationError) {
                    show(RemoteFiles.message(for: error))
                }
            }
        }
    }

    @objc private func cancel(_ sender: Any?) {
        // Stops a connection under way; the sheet stays for another try. Otherwise it closes.
        if mounts.isConnecting {
            mounts.cancel()
            setBusy(false)
            return
        }
        if let connection {
            self.connection = nil
            connection.cancel()
            connecting?.cancel()
            connecting = nil
            setBusy(false)
            return
        }
        dismiss(nil)
    }

    @objc private func clearRecents(_ sender: NSButton) {
        settings.clearRecents()
        address.removeAllItems()
        sender.isHidden = true
    }

    private func setBusy(_ busy: Bool) {
        busy ? spinner.startAnimation(nil) : spinner.stopAnimation(nil)
        connectButton.isEnabled = !busy
        address.isEnabled = !busy
        kindPicker.isEnabled = !busy
        clearRecents.isEnabled = !busy
        nearby.isEnabled = !busy
        ftpProtection.isEnabled = !busy
        ftpPassword.isEnabled = !busy
        serverUser.isEnabled = !busy
        for field in [cloudName, cloudBucket, cloudSecret, profileName, startFolder, s3Name, s3Bucket, s3Region, s3Endpoint, s3KeyID, s3Secret] { field.isEnabled = !busy }
        if busy { message.isHidden = true }
    }

    private func show(_ text: String) {
        message.stringValue = text
        message.isHidden = false
    }
}
