import AppKit

extension SavedDestination {
    @MainActor static func capture(_ destination: Destination, services: BrowserServices) -> SavedDestination? {
        func location(_ url: URL, kind: String, query: String? = nil) -> SavedDestination? {
            guard url.isFileURL, validPath(url.path), !services.copies.isClipboardStaging(url) else { return nil }
            if let (server, top) = services.remote.copies.server(containing: url),
               let path = services.remote.copies.serverPath(of: url, top: top) {
                return SavedDestination(kind: kind, path: path, server: server.id, query: query)
            }
            guard !services.copies.contains(url), !services.remote.copies.contains(url),
                  !ReadOnlyCopies.contains(url, copies: services.copies) else { return nil }
            return SavedDestination(kind: kind, path: url.path, query: query)
        }
        switch destination {
        case .folder(let url): return location(url, kind: "folder")
        case .search(let text, let scope):
            guard !text.isEmpty, text.utf8.count <= 8192 else { return nil }
            if let scope { return location(scope, kind: "search", query: text) }
            return SavedDestination(kind: "search", query: text)
        case .computer: return SavedDestination(kind: "computer")
        case .recents: return SavedDestination(kind: "recents")
        case .duplicates: return SavedDestination(kind: "duplicates")
        }
    }

    @MainActor func destination(services: BrowserServices) -> Destination? {
        func location() -> URL? {
            guard let path, Self.validPath(path) else { return nil }
            if let server {
                guard RemoteServer.isValidID(server), services.remote.servers.server(id: server) != nil,
                      !path.split(separator: "/").contains("..") else { return nil }
                return RemoteCopies.url(forRemotePath: path, top: services.remote.copies.top(of: server))
            }
            let url = URL(fileURLWithPath: path)
            guard !services.copies.contains(url), !services.remote.copies.contains(url), !services.copies.isClipboardStaging(url),
                  !ReadOnlyCopies.contains(url, copies: services.copies) else { return nil }
            return url
        }
        switch kind {
        case "folder": return location().map(Destination.folder)
        case "search":
            guard let query, !query.isEmpty, query.utf8.count <= 8192 else { return nil }
            if path == nil && server == nil { return .search(query, scope: nil) }
            guard let scope = location() else { return nil }
            return .search(query, scope: scope)
        case "computer" where path == nil && server == nil && query == nil: return .computer
        case "recents" where path == nil && server == nil && query == nil: return .recents
        case "duplicates" where path == nil && server == nil && query == nil: return .duplicates
        default: return nil
        }
    }
}

extension BrowserWindowController {
    /// Where each tab and pane is, for workspaces. A pane waiting for its share or disk counts as being there.
    var snapshot: [String] { panes.map { savedPath(of: $0, inSession: false) } }

    /// Where `tab` is saved: the folder it waits for, else its own. A container's files are gone after quitting, and
    /// the session keeps no folder it can't capture (an archive's copy, clipboard staging): such a tab comes back at
    /// home. A server's folder is kept (opening the workspace connects to it again).
    func savedPath(of tab: Pane, inSession: Bool) -> String {
        if let waiting = tab.waiting { return waiting.path }
        if services.copies.containerCopies.contains(tab.location) { return Places.home.path }
        if inSession, SavedDestination.capture(.folder(tab.location), services: services) == nil { return Places.home.path }
        return tab.location.path
    }

    /// Each pane's view, for workspaces (`BrowserViewMode` raw values, in `snapshot`'s order).
    var snapshotModes: [Int] { panes.map(savedMode) }

    private func savedMode(of tab: Pane) -> Int { tab.waiting?.mode ?? tab.browser.mode.rawValue }

    /// Shares that tabs are waiting for: where each was mounted → the address that mounts it again.
    var waitingShares: [String: String] {
        var shares: [String: String] = [:]
        for case let waiting? in allPanes.map(\.waiting) {
            if let mountPoint = waiting.mountPoint, let address = waiting.address { shares[mountPoint] = address }
        }
        return shares
    }

    /// Tabs kept for a folder they can't show yet, on show or not. Held only for as long as it takes to read them.
    var waitingPanes: [(pane: Pane, folder: WaitingFolder)] {
        allPanes.compactMap { pane in pane.waiting.map { (pane, $0) } }
    }

    /// Keeps `pane` for `folder` until it can go there.
    func wait(_ pane: Pane, for folder: WaitingFolder) {
        guard allPanes.contains(where: { $0 === pane }) else { return }
        pane.waiting = folder
    }

    /// `pane` no longer waits (its folder is gone); it stays where it is.
    func stopWaiting(_ pane: Pane) {
        guard allPanes.contains(where: { $0 === pane }) else { return }
        pane.waiting = nil
    }

    /// The workspace of this window's tabs (a tab added later with ⌘T belongs to it too).
    var groupWorkspaceName: String? {
        guard let window else { return workspaceName }
        return services.workspaces.ownedControllers(of: window).lazy.compactMap(\.workspaceName).first
    }

    /// Puts each pane in its saved view (nil: as it is), without changing the view new windows open in.
    func applyModes(_ modes: [Int?]) {
        let focused = pane
        for (p, raw) in zip(panes, modes) {
            guard let raw, let mode = BrowserViewMode(rawValue: raw) else { continue }
            p.browser.restoreMode(mode)
        }
        // Changing a view focuses it: the pane that had focus gets it back.
        focused.browser.focus(in: window)
        syncViewModeItem()
    }

    /// Shows `url` in `target`, in the view `mode` (raw value) if given, without adding to its history. A tab in the
    /// background changes nothing else: focus and the window's controls stay as they are.
    func navigatePane(_ target: Pane, to url: URL, mode: Int? = nil) {
        guard !isClosed, allPanes.contains(where: { $0 === target }) else { return }
        go(.folder(url.lexicallyStandardized), in: target, recordHistory: false)
        guard let mode, let viewMode = BrowserViewMode(rawValue: mode) else { return }
        guard isOnShow(target) else { return target.browser.restoreMode(viewMode) }
        let focused = pane
        target.browser.restoreMode(viewMode)
        focused.browser.focus(in: window)
        syncViewModeItem()
    }

    var snapshotNavigation: [SavedNavigation] { panes.map(savedNavigation) }

    /// A tab's history and place; one that is still to go to a search or Recents saves that place.
    private func savedNavigation(of tab: Pane) -> SavedNavigation {
        SavedNavigation(current: SavedDestination.capture(tab.deferred ?? tab.destination, services: services),
            back: tab.history.back.suffix(SavedNavigation.limit).compactMap { SavedDestination.capture($0, services: services) },
            forward: tab.history.forward.suffix(SavedNavigation.limit).compactMap { SavedDestination.capture($0, services: services) })
    }

    /// For each side, in `snapshot`'s order, the tabs left and right of the one on show, saved by the rules for panes.
    func snapshotPaneTabs(includingNavigation: Bool) -> [SavedPaneTabs] {
        sides.map { side in
            @MainActor func saved(_ tabs: ArraySlice<Pane>) -> [SavedPaneTab] {
                tabs.map { tab in
                    SavedPaneTab(path: savedPath(of: tab, inSession: includingNavigation), mode: savedMode(of: tab),
                                 navigation: includingNavigation ? savedNavigation(of: tab) : nil)
                }
            }
            return SavedPaneTabs(before: saved(side.tabs[..<side.shown]), after: saved(side.tabs[(side.shown + 1)...]))
        }
    }

    func restoreNavigation(_ planned: [WorkspacePlan.Pane]) {
        for (pane, saved) in zip(panes, planned) {
            guard let current = restoreHistory(saved.navigation, of: pane) else { continue }
            go(current, in: pane, recordHistory: false, countVisit: false)
        }
        if let index = planned.firstIndex(where: \.active), panes.indices.contains(index) {
            panes[index].browser.focus(in: window)
        }
    }

    /// Puts back `tab`'s Back and Forward history, and says where it was when that was a search, Recents or Duplicates
    /// it isn't at yet.
    func restoreHistory(_ navigation: SavedNavigation?, of tab: Pane) -> Destination? {
        guard let navigation else { return nil }
        tab.history.back = navigation.back.compactMap { $0.destination(services: services) }
        tab.history.forward = navigation.forward.compactMap { $0.destination(services: services) }
        // Reopening a session must not initiate a server login. Its waiting pane keeps the history until opened.
        guard tab.waiting == nil, navigation.current?.server == nil, let current = navigation.current?.destination(services: services),
              current != tab.destination else { return nil }
        if case .folder = current { return nil }
        return current
    }

    /// Builds the planned tabs around the pane on show of side `side`, without showing them: each at its folder (Home
    /// while it waits for one) in its view, with its history. A search, Recents or Duplicates it was at runs once the
    /// tab is first shown.
    func restoreBackgroundTabs(_ planned: WorkspacePlan.Pane, inSide side: Int) {
        guard !isClosed, sides.indices.contains(side), !planned.before.isEmpty || !planned.after.isEmpty else { return }
        let restoring = (planned.before + planned.after).map { saved in
            let folder = saved.waiting == nil && !saved.path.isEmpty ? URL(filePath: saved.path, directoryHint: .isDirectory) : Places.home
            let tab = Pane(location: folder, services: services)
            configure(tab)
            if saved.waiting == nil, let mode = saved.mode.flatMap(BrowserViewMode.init(rawValue:)) { tab.browser.restoreMode(mode) }
            return (tab, saved)
        }
        let shown = sides[side].shown
        sides[side].tabs.insert(contentsOf: restoring[planned.before.count...].map(\.0), at: shown + 1)
        sides[side].tabs.insert(contentsOf: restoring[..<planned.before.count].map(\.0), at: shown)
        sides[side].shown = shown + planned.before.count
        for (tab, saved) in restoring {
            go(.folder(tab.location), in: tab, recordHistory: false, countVisit: false)
            tab.waiting = saved.waiting
            tab.deferred = restoreHistory(saved.navigation, of: tab)
        }
        updateHeaders()
    }
}
