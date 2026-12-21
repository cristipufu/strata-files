import AppKit

/// Connect to Server, a saved server's sheet, connecting to one and disconnecting.
extension BrowserWindowController {
    /// Go ▸ Connect to Server…: mounts a share (macOS asks for the login), then shows it.
    @objc func connectToServer(_ sender: Any?) {
        guard let window, window.attachedSheet == nil else { return }
        contentViewController?.presentAsSheet(serverController())
    }

    @objc func manageConnections(_ sender: Any?) {
        guard !isClosed, let window, window.attachedSheet == nil else { return }
        let origin = pane
        let revision = origin.browser.navigationRevision
        let manager = ConnectionsController(remote: services.remote, editor: { [weak self, weak origin] definition in
            guard let self, let origin, !isClosed, origin.browser.navigationRevision == revision,
                  panes.contains(where: { $0 === origin }) else { return nil }
            return serverController(editing: definition, in: origin)
        }, open: { [weak self, weak origin] connection in
            guard let self, let origin, !isClosed, origin.browser.navigationRevision == revision,
                  connection.isCurrent(in: services.remote) else { return }
            switch connection {
            case .server(let server): openServer(server, in: origin)
            case .share(let share): openShare(share, in: origin)
            }
        })
        contentViewController?.presentAsSheet(manager)
    }

    func editConnection(_ connection: SavedConnection) {
        guard let window, window.attachedSheet == nil else { return }
        contentViewController?.presentAsSheet(serverController(editing: connection))
    }

    /// Build the native sheet with the same server owner as the window, including when editing saved settings.
    func serverController(editing connection: SavedConnection? = nil, in originatingPane: Pane? = nil) -> ConnectToServerController {
        let origin = originatingPane ?? pane
        let revision = origin.browser.navigationRevision
        let controller = ConnectToServerController(editing: connection, settings: services.connectionSettings,
                                                   shares: services.remote.shares, mounts: ServerMountSession(mounter: services.remote.mounter),
                                                   connections: services.remote.connections)
        controller.onConnected = { [weak self, weak origin] mounted in
            guard let self, !isClosed, let origin, origin.browser.navigationRevision == revision, allPanes.contains(where: { $0 === origin }) else { return }
            go(.folder(mounted.lexicallyStandardized), in: origin)
        }
        controller.onServer = { [weak self, weak origin] server in
            guard let self, !isClosed, let origin, origin.browser.navigationRevision == revision, allPanes.contains(where: { $0 === origin }) else { return }
            openServer(server, in: origin)
        }
        return controller
    }

    /// Connects to `server` (saying so over the folder, with Cancel) and shows where browsing starts: its saved
    /// folder, or where the login starts (a bucket's top).
    @discardableResult
    func openServer(_ server: RemoteServer, in origin: Pane? = nil) -> Task<Void, Never> {
        let browsing = services.remoteBrowsing
        return connect(to: server.name, in: origin) { try await browsing.open(server) }
    }

    /// Like other folder opens, a reconnect belongs to the originating pane. A profile that's
    /// removed or edited while macOS asks for credentials cannot redirect that pane.
    @discardableResult
    func openShare(_ share: SavedShare, in origin: Pane? = nil) -> Task<Void, Never> {
        let remote = services.remote
        let mounted = services.places.snapshot.mountedVolume(for: share.address)
        return connect(to: share.name, in: origin) {
            try await remote.open(share, mountedAt: mounted?.url)
        }
    }

    private func connect(to name: String, in origin: Pane?,
                         operation: @escaping @Sendable () async throws -> URL) -> Task<Void, Never> {
        return openFolder(in: origin,
                          notice: .init(symbol: "network", text: String(localized: "Connecting to “\(name)”…", comment: "A server's name")),
                          operation: operation) { [weak self] error in
            guard !(error is CancellationError), let self, let window, window.attachedSheet == nil else { return }
            let alert = NSAlert()
            alert.messageText = String(localized: "Couldn’t connect to “\(name)”", comment: "A server's name")
            alert.informativeText = RemoteFiles.message(for: error)
            services.windows.sheet(alert, window) { _ in }
        }
    }

    /// Ends the connection to `server` and forgets its files here; panes showing them go home.
    func disconnectServer(_ server: RemoteServer) {
        services.remote.connections.disconnect(server)
    }
}
