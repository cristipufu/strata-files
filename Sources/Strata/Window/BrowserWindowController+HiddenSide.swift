import AppKit

/// The side Dual Pane hid, as a session keeps a pane and its tabs: kept with its window only, never saved.
struct HiddenSide {
    /// 0 left, 1 right.
    var edge: Int
    /// One window tab with that side alone: its tab on show, the tabs around it, their views and histories, and the
    /// shares they are on.
    var workspace: Workspace
    let serverFolders: [String: RemoteServer]

    /// A live side may resume its existing connections. A session restored after quitting always waits.
    func resume(_ pane: WorkspacePlan.Pane, using remote: RemoteServices, connected: Set<RemoteServer>) -> WorkspacePlan.Pane {
        func resolve(_ tab: WorkspacePlan.Pane) -> WorkspacePlan.Pane {
            guard let server = serverFolders[tab.path] else { return tab }
            var restored = tab
            let folder = URL(filePath: tab.path, directoryHint: .isDirectory)
            guard remote.copies.server(containing: folder)?.server == server else {
                restored.path = Places.home.path
                restored.navigation = nil
                restored.waiting = nil
                return restored
            }
            restored.waiting = connected.contains(server) && remote.status.connected.contains(server.id) ? nil
                : WaitingFolder(path: tab.path, mode: tab.mode, server: server.id)
            return restored
        }
        var shown = resolve(pane)
        shown.before = pane.before.map(resolve)
        shown.after = pane.after.map(resolve)
        return shown
    }
}

/// Dual Pane on and off. Turning it off keeps what the hidden side was when pane tabs are in use; turning it on again
/// brings that side back on its edge, by the rules a session is restored by.
extension BrowserWindowController {
    /// Adds a second pane (at `url`, or where the current one is), or closes the side without focus and every tab in it.
    /// Without `url`, a side Dual Pane hid comes back instead; asked again while that side's folders are still being
    /// looked at, it stays single pane.
    func toggleDualPane(at url: URL?) {
        changeSides {
            let wasRestoring = cancelHiddenSideRestore()
            if isDualPane {
                hideOtherSide()
            } else if url == nil, wasRestoring {
                return
            } else if url == nil, let hiddenSide {
                return restore(hiddenSide)
            } else {
                hiddenSide = nil
                addSecondPane(at: url ?? pane.location)
            }
            dualPaneChanged()
        }
    }

    private func hideOtherSide() {
        guard let closing = sides.firstIndex(where: { $0.pane !== pane }) else { return }
        hiddenSide = remembers(closing) ? record(of: closing) : nil
        sides[closing].tabs.forEach { $0.stopBackgroundWork() }
        split.panes.remove(sides[closing].container)
        sides.remove(at: closing)
        invalidateComparisonsIfNeeded()
    }

    private func addSecondPane(at folder: URL) {
        let second = Pane(location: folder, services: services)
        configure(second)
        addSide(second, at: sides.count)
    }

    /// Takes back a restore under way, saying whether there was one.
    @discardableResult
    func cancelHiddenSideRestore() -> Bool {
        let pending = hiddenSideRequest != nil
        hiddenSideRestore?.cancel()
        hiddenSideRestore = nil
        hiddenSideRequest = nil
        return pending
    }

    /// Pane tabs outlive the setting: a side holding several is kept even with it off.
    private func remembers(_ side: Int) -> Bool {
        services.preferences.tabsInPanes || sides[side].tabs.count > 1
    }

    /// `side` as the session saves it, with its shares captured as a workspace captures them.
    private func record(of side: Int) -> HiddenSide {
        let around = snapshotPaneTabs(includingNavigation: true)[side]
        var workspace = Workspace(name: "", tabs: [[savedPath(of: sides[side].pane, inSession: true)]],
                                  modes: [[snapshotModes[side]]], navigation: [[snapshotNavigation[side]]],
                                  paneTabs: around.isEmpty ? nil : [[around]])
        var shares = Workspaces.shares(for: workspace.allPaths, on: services.places.snapshot.volumes) ?? [:]
        for case let waiting? in sides[side].tabs.map(\.waiting) {
            guard let mountPoint = waiting.mountPoint, let address = waiting.address, shares[mountPoint] == nil else { continue }
            shares[mountPoint] = address
        }
        workspace.shares = shares.isEmpty ? nil : shares
        var serverFolders: [String: RemoteServer] = [:]
        for tab in sides[side].tabs where tab.waiting == nil {
            if let server = services.remote.copies.server(containing: tab.location)?.server { serverFolders[tab.location.path] = server }
        }
        return HiddenSide(edge: side, workspace: workspace, serverFolders: serverFolders)
    }

    /// Brings `record`'s side back once its folders are looked at, away from the main thread. Only the latest request
    /// lands: another toggle or closing the window replaces it.
    private func restore(_ record: HiddenSide) {
        let request = UUID(), workspaces = services.workspaces, remote = services.remote
        hiddenSideRequest = request
        hiddenSideRestore = Task { [weak self] in
            let plan = await workspaces.plan(record.workspace)
            var connected = Set<RemoteServer>()
            for server in Set(record.serverFolders.values) {
                guard !Task.isCancelled else { return }
                if await remote.sessions.connectedBackend(for: server) != nil { connected.insert(server) }
            }
            guard let self, hiddenSideRequest == request, !isClosed, !isDualPane else { return }
            hiddenSideRequest = nil
            hiddenSideRestore = nil
            hiddenSide = nil
            changeSides {
                if let planned = plan.tabs.first?.first {
                    bringBack(record.resume(planned, using: remote, connected: connected), at: min(record.edge, sides.count))
                } else {
                    addSecondPane(at: pane.location)
                }
                dualPaneChanged()
            }
        }
    }

    /// The planned tab on show at `edge`, then the tabs around it. Its view is set before it joins the window, so the
    /// focus stays where it is; a tab waiting for its folder is registered before its history is put back, which leaves
    /// it waiting.
    private func bringBack(_ planned: WorkspacePlan.Pane, at edge: Int) {
        let folder = planned.waiting == nil && !planned.path.isEmpty ? URL(filePath: planned.path, directoryHint: .isDirectory) : Places.home
        let shown = Pane(location: folder, services: services)
        configure(shown)
        if planned.waiting == nil, let mode = planned.mode.flatMap(BrowserViewMode.init(rawValue:)) { shown.browser.restoreMode(mode) }
        addSide(shown, at: edge, countVisit: false)
        guard !isClosed else { return }
        if let waiting = planned.waiting { wait(shown, for: waiting) }
        if let current = restoreHistory(planned.navigation, of: shown) {
            go(current, in: shown, recordHistory: false, countVisit: false)
        }
        restoreBackgroundTabs(planned, inSide: edge)
    }

    private func addSide(_ tab: Pane, at index: Int, countVisit: Bool = true) {
        sides.insert(PaneSide(tab), at: index)
        wireStrip(of: sides[index].container)
        split.panes.add(sides[index].container, at: index)
        guard !isClosed else { return }
        go(.folder(tab.location), in: tab, recordHistory: false, countVisit: countVisit)
    }

    private func dualPaneChanged() {
        guard !isClosed else { return }
        refreshPanels()
        // Filled symbol while two panes are showing.
        toolbarItems.dualPane?.image = NSImage(systemSymbolName: isDualPane ? "rectangle.split.2x1.fill" : "rectangle.split.2x1",
                                      accessibilityDescription: String(localized: "Dual Pane"))
        updateHeaders()
    }
}
