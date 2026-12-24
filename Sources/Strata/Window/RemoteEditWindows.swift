import AppKit

/// Active drafts belong to the server environment. A second pane editing the same remote name reopens its window.
@MainActor final class RemoteEditWindows {
    private struct Key: Hashable { let server: RemoteServer; let path: FilePathKey }
    private var windows: [Key: RemoteEditPanel] = [:]
    private let remote: RemoteServices
    private let storage: SecureStorage.Context
    private let show: (NSWindow) -> Void

    init(remote: RemoteServices, storage: SecureStorage.Context, show: @escaping (NSWindow) -> Void) {
        self.remote = remote
        self.storage = storage
        self.show = show
    }

    func open(server: RemoteServer, path: String, editor: URL, origin: @escaping () -> Bool) -> (() -> Void)? {
        guard origin(), server.kind == .sftp, remote.servers.server(id: server.id) == server else { return nil }
        let key = Key(server: server, path: FilePathKey(path))
        if let existing = windows[key]?.window { show(existing); return nil }
        let panel = RemoteEditPanel(name: RemotePath.name(path), address: server.address, close: { [weak self] in self?.windows[key] = nil })
        guard let window = panel.window else { return nil }
        windows[key] = panel
        show(window)
        guard windows[key] === panel else { return nil }
        guard origin(), windows[key] === panel else { panel.close(); return nil }
        let remote = remote, storage = storage
        panel.prepare(editor: editor, current: origin, checkout: {
            guard let backend = try await remote.sessions.backend(for: server) as? SFTPBackend else { throw RemoteError.unknownServer }
            try Task.checkCancellation()
            return try await backend.checkoutForEditing(path, on: server, storage: storage)
        }, publish: { document, revision in
            guard let backend = await remote.sessions.connectedBackend(for: server) as? SFTPBackend else { throw POSIXError(.ENOTCONN) }
            try Task.checkCancellation()
            let result = try await backend.publish(document, expected: revision)
            let folder = RemoteCopies.url(forRemotePath: RemotePath.parent(path), top: remote.copies.top(of: server.id))
            if case .published = result { await remote.files.invalidate(folder) }
            return result
        })
        return { [weak panel] in panel?.cancelPreparation() }
    }

    isolated deinit { for panel in windows.values { panel.close() } }
}

final class RemoteEditPanel: NSWindowController, NSWindowDelegate {
    private let status = NSTextField(wrappingLabelWithString: "")
    private let recovery = NSTextField(wrappingLabelWithString: "")
    private let retryButton = NSButton(title: String(localized: "Retry"), target: nil, action: nil)
    private let revealButton = NSButton(title: String(localized: "Show in Finder"), target: nil, action: nil)
    private var draft: URL?
    private var preparing: Task<Void, Never>?
    private var session: RemoteEditSession?
    private var onClose: (() -> Void)?

    init(name: String, address: String, close: @escaping () -> Void) {
        onClose = close
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 490, height: 190), styleMask: [.titled, .closable, .resizable],
                            backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        panel.title = name
        super.init(window: panel)
        let host = NSTextField(labelWithString: address)
        host.textColor = .secondaryLabelColor
        status.stringValue = String(localized: "Preparing…")
        recovery.isSelectable = true
        recovery.font = .systemFont(ofSize: 11)
        recovery.textColor = .secondaryLabelColor
        for button in [retryButton, revealButton] { button.target = self; button.isEnabled = false }
        retryButton.action = #selector(retry)
        revealButton.action = #selector(reveal)
        let buttons = NSStackView(views: [revealButton, retryButton])
        let content = NSStackView(views: [host, status, recovery, buttons])
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 12
        content.edgeInsets = NSEdgeInsets(top: 16, left: 18, bottom: 16, right: 18)
        panel.contentView = content
        panel.contentMinSize = NSSize(width: 420, height: 190)
        panel.delegate = self
        panel.center()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func prepare(editor: URL, current: @escaping () -> Bool, checkout: @escaping () async throws -> SFTPEditDocument,
                 publish: @escaping (SFTPEditDocument, SFTPEditDocument.Revision) async throws -> SFTPEditDocument.Save) {
        preparing = Task { [weak self] in
            do {
                try Task.checkCancellation()
                let document = try await checkout()
                guard !Task.isCancelled, let self, current(), onClose != nil else {
                    await document.discardUnopened()
                    self?.close()
                    return
                }
                preparing = nil
                draft = document.draft
                revealButton.isEnabled = true
                let session = RemoteEditSession(revision: document.revision, publish: { try await publish(document, $0) },
                                                update: { [weak self] state in self?.show(state) })
                self.session = session
                try session.watch(document.draft)
                // Install the watcher before opening the draft. The editor can save immediately on launch.
                NSWorkspace.shared.open([document.draft], withApplicationAt: editor, configuration: NSWorkspace.OpenConfiguration()) { [weak self] _, error in
                    guard let error else { return }
                    Task { @MainActor [weak self] in self?.openingFailed(error) }
                }
            } catch {
                guard !Task.isCancelled, let self else { return }
                preparing = nil
                guard current(), onClose != nil else { return close() }
                openingFailed(error)
            }
        }
    }

    func cancelPreparation() {
        if preparing != nil { close() }
    }

    private func openingFailed(_ error: Error) {
        session?.stop()
        session = nil
        status.stringValue = RemoteFiles.message(for: error)
    }

    private func show(_ state: RemoteEditSession.State) {
        retryButton.isEnabled = false
        switch state {
        case .watching: status.stringValue = String(localized: "Editor saves upload while this window is open.")
        case .saving: status.stringValue = String(localized: "Uploading…")
        case .saved(let backup):
            status.stringValue = String(localized: "Saved to the server.")
            recovery.stringValue = String(localized: "Previous server version: \(backup)")
        case .failed(let reason):
            status.stringValue = reason
            retryButton.isEnabled = true
        case .stopped: break
        }
    }

    @objc private func retry() { session?.retry() }
    @objc private func reveal() { if let draft { NSWorkspace.shared.activateFileViewerSelecting([draft]) } }

    func windowWillClose(_ notification: Notification) {
        preparing?.cancel()
        preparing = nil
        session?.stop()
        session = nil
        let done = onClose
        onClose = nil
        done?()
    }
}
