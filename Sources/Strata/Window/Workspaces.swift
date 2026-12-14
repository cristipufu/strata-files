import AppKit
import Synchronization

extension Notification.Name {
    /// A workspace was saved, updated, renamed or deleted.
    static let workspacesChanged = Notification.Name("StrataWorkspacesChanged")
}

/// Whether a share or disk is mounted at a path, as the kernel says at once, never waiting on the disk.
nonisolated struct MountLookup: Sendable {
    let isMounted: @Sendable (String) -> Bool

    static let kernel = MountLookup { MountPoints.current().contains($0) }
}

final class Workspaces {
    static var shared: Workspaces { BrowserServices.shared.workspaces }

    private weak var services: BrowserServices?
    private let preferences: Prefs
    private let remote: RemoteServices
    private let windows: BrowserWindows
    private let key = "workspaces"
    /// Workspaces whose folders are being looked at before they open.
    private var planning: Set<String> = []

    /// Whether a saved folder is there, read on a thread of its own.
    nonisolated private let folderIsThere: @Sendable (String) -> Bool
    nonisolated private let mounts: MountLookup
    /// How long opening a workspace waits for a folder's disk to answer.
    nonisolated private let patience: Duration

    init(services: BrowserServices, patience: Duration = .seconds(2), mounts: MountLookup = .kernel,
         folderIsThere: @escaping @Sendable (String) -> Bool = Workspaces.isThere) {
        self.services = services
        preferences = services.preferences
        remote = services.remote
        windows = services.windows
        self.patience = patience
        self.mounts = mounts
        self.folderIsThere = folderIsThere
    }

    /// Only this environment’s live tabs contribute to a saved workspace.
    func ownedControllers(of window: NSWindow) -> [BrowserWindowController] {
        guard let services else { return [] }
        return windows.tabs(window).filter { $0.services === services && !$0.isClosed }
    }

    /// Sorted by name.
    var all: [Workspace] {
        get {
            guard let data = preferences.defaults.data(forKey: key) else { return [] }
            return (try? JSONDecoder().decode([Workspace].self, from: data)) ?? []
        }
        set {
            let sorted = newValue.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            preferences.defaults.set(try? JSONEncoder().encode(sorted), forKey: key)
            preferences.notifications.post(name: .workspacesChanged, object: nil)
        }
    }

    /// By name: spelled exactly, else ignoring case.
    func named(_ name: String) -> Workspace? {
        let saved = all
        return saved.first { $0.name == name } ?? saved.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    // MARK: - Saving

    /// A workspace named `name` of `controllers`' tabs and panes, as they are now.
    /// Panes waiting for a share keep its address, so the folder still opens next time; so do folders on a share the
    /// disks haven't been read for yet, by the address saved with the workspace before.
    static func workspace(named name: String, of controllers: [BrowserWindowController], includingNavigation: Bool = false) -> Workspace {
        let services = controllers.first?.services
        let paneTabs = controllers.map { $0.snapshotPaneTabs(includingNavigation: includingNavigation) }
        var workspace = Workspace(name: name, tabs: controllers.map(\.snapshot), modes: controllers.map(\.snapshotModes), saved: Date(),
                                  paneTabs: paneTabs.joined().allSatisfy(\.isEmpty) ? nil : paneTabs)
        // Every tab's folder counts, so a share used only by a tab in the background keeps its address.
        let paths = workspace.allPaths
        let volumes = services?.places.snapshot.volumes ?? []
        var found = shares(for: paths, on: volumes) ?? [:]
        for controller in controllers { found.merge(controller.waitingShares) { current, _ in current } }
        let saved = (name.isEmpty ? nil : services?.workspaces.named(name)?.shares) ?? [:]
        found.merge(unread(saved, holding: paths, on: volumes)) { current, _ in current }
        workspace.shares = found.isEmpty ? nil : found
        if includingNavigation {
            workspace.navigation = controllers.map(\.snapshotNavigation)
            workspace.activePanes = controllers.map { owner in owner.panes.firstIndex { $0 === owner.pane } ?? 0 }
            let shown = controllers.first?.window.map { services?.windows.selectedTab($0) ?? $0 }
            let selected = controllers.first(where: { $0.window === shown })?.window ?? controllers.first?.window
            workspace.selectedTab = controllers.firstIndex { $0.window === selected } ?? 0
            workspace.frame = (selected ?? controllers.first?.window).flatMap { SavedWindowFrame($0.frame) }
            workspace.tabs = controllers.map { owner in owner.panes.map { owner.savedPath(of: $0, inSession: true) } }
        }
        return workspace
    }

    /// Of `saved` (mount point → address), those some of `paths` are on where `volumes` (the disks last read) has no
    /// disk at that mount point: a disk read there says what it is, a local disk named like the share included.
    static func unread(_ saved: [String: String], holding paths: [String], on volumes: [Place]) -> [String: String] {
        let read = Set(volumes.map(\.url.path))
        return saved.filter { mountPoint, _ in
            let top = mountPoint.hasSuffix("/") ? mountPoint : mountPoint + "/"
            return !read.contains(mountPoint) && paths.contains { $0 == mountPoint || $0.hasPrefix(top) }
        }
    }

    /// The network shares `paths` are on, with the address each mounts from, as `volumes` (the disks last read) say:
    /// a path is on the innermost volume it's inside. Only the kinds Connect to Server supports are kept, never with
    /// a password.
    static func shares(for paths: [String], on volumes: [Place]) -> [String: String]? {
        var found: [String: String] = [:]
        for path in paths where !path.isEmpty {
            let inside = volumes.filter { volume in
                let top = volume.url.path
                return path == top || path.hasPrefix(top.hasSuffix("/") ? top : top + "/")
            }
            guard let volume = inside.max(by: { $0.url.path.count < $1.url.path.count }),
                  let address = volume.remountAddress,
                  ServerConnection.schemes.contains(address.scheme?.lowercased() ?? "") else { continue }
            found[volume.url.path] = ServerConnection.displayString(address)
        }
        return found.isEmpty ? nil : found
    }

    /// Saves (or replaces, by name) `workspace`, and marks the windows it was made of as that workspace.
    func save(_ workspace: Workspace, from controllers: [BrowserWindowController]) {
        // Exactly that one: names saved before differing only by case are separate workspaces.
        var saved = all.filter { $0.name != workspace.name }
        saved.append(workspace)
        all = saved
        controllers.filter { $0.services === services && !$0.isClosed }.forEach { $0.workspaceName = workspace.name }
    }

    /// Asks for a name (showing what's saved) and saves every tab of `window` and its panes.
    func saveCurrent(from window: NSWindow) {
        let controllers = ownedControllers(of: window)
        guard !controllers.isEmpty, let content = window.contentViewController else { return }
        let sheet = SaveWorkspaceController(window: window, workspaces: self)
        content.presentAsSheet(sheet)
    }

    /// Saves `window`'s tabs and panes as they are now into the workspace it was opened from (or saved as).
    func update(_ name: String, from window: NSWindow) {
        let controllers = ownedControllers(of: window)
        guard !controllers.isEmpty, let existing = named(name) else { return }
        save(Self.workspace(named: existing.name, of: controllers), from: controllers)
    }

    enum RenameResult { case renamed, taken, gone }

    func rename(_ name: String, to newName: String) -> RenameResult {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        var saved = all
        guard !trimmed.isEmpty, let index = saved.firstIndex(where: { $0.name == name }) else { return .gone }
        if saved.contains(where: { $0.name != name && $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }) { return .taken }
        saved[index].name = trimmed
        all = saved
        for controller in openControllers(named: name) { controller.workspaceName = trimmed }
        return .renamed
    }

    func delete(_ name: String) {
        all.removeAll { $0.name == name }
        for controller in openControllers(named: name) { controller.workspaceName = nil }
    }

    /// Asks first (there's no undo), then deletes.
    func confirmDelete(_ name: String, in window: NSWindow?) {
        let alert = NSAlert()
        alert.messageText = String(localized: "Delete the workspace “\(name)”?")
        alert.informativeText = String(localized: "Its folders stay where they are; only the saved setup goes.")
        alert.addButton(withTitle: String(localized: "Delete", comment: "Alert button: delete for good"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.buttons[0].hasDestructiveAction = true
        if let window {
            alert.beginSheetModal(for: window) { [self] response in
                MainActor.assumeIsolated { if response == .alertFirstButtonReturn { delete(name) } }
            }
        } else if alert.runModal() == .alertFirstButtonReturn {
            delete(name)
        }
    }

    /// Asks for a new name for `name`, as a sheet on `window` (or on its own).
    func askToRename(_ name: String, in window: NSWindow?) {
        let alert = NSAlert()
        alert.messageText = String(localized: "Rename Workspace")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = name
        field.placeholderString = String(localized: "Name", comment: "Placeholder: the new workspace's name")
        ThemeStyle.bind(field, to: .preview)
        alert.accessoryView = field
        alert.addButton(withTitle: String(localized: "Rename", comment: "Button: rename the workspace"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.window.initialFirstResponder = field
        let done: (NSApplication.ModalResponse) -> Void = { [self] response in
            guard response == .alertFirstButtonReturn else { return }
            let newName = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !newName.isEmpty, newName != name else { return }
            if rename(name, to: newName) == .taken {
                let taken = NSAlert()
                taken.messageText = String(localized: "There’s already a workspace named “\(newName)”")
                taken.informativeText = String(localized: "Pick another name, or delete that workspace first.")
                if let window { taken.beginSheetModal(for: window) } else { taken.runModal() }
            }
        }
        if let window {
            alert.beginSheetModal(for: window) { response in MainActor.assumeIsolated { done(response) } }
        } else {
            done(alert.runModal())
        }
    }

    // MARK: - Opening

    /// The windows (tabs) opened from, or saved as, the workspace `name`.
    func openControllers(named name: String) -> [BrowserWindowController] {
        guard let services else { return [] }
        return services.windows.controllers().filter { $0.services === services && $0.workspaceName == name && !$0.isClosed }
    }

    /// Windows brought forward, or connecting to their shares or servers, right now: choosing their workspace again
    /// meanwhile only shows them. Held weakly, so a closed window's read that never ends holds nothing up.
    private let busy = NSHashTable<BrowserWindowController>.weakObjects()
    /// Reads of whether a folder is there, while they're under way. Kept away from the main actor, so asking never
    /// waits its turn there.
    nonisolated private let reading = Mutex<[String: (token: UUID, task: Task<Bool, Never>)]>([:])

    /// Whether a folder is there for opening a workspace. Only one that doesn't exist is gone: one Strata may not read
    /// (access not granted yet, a folder above it locked) is still opened, and says why.
    nonisolated static func isThere(_ path: String) -> Bool {
        var info = stat()
        if stat(path, &info) == 0 { return true }
        return errno != ENOENT && errno != ENOTDIR
    }

    /// Opens `workspace`: its window comes forward when it's open; otherwise its folders are looked at, away from the
    /// main thread, and it opens in a new window. Opened from its own window (`from`: the sidebar, the menus), the
    /// window goes back to the workspace as it was saved, in the same place on screen; bringing it forward would do
    /// nothing you could see.
    @discardableResult
    func open(_ workspace: Workspace, from current: NSWindow? = nil) -> Task<Void, Never>? {
        services?.windowSession.cancelRestoration()
        var replacing: NSWindow?
        if !workspace.name.isEmpty, let open = openControllers(named: workspace.name).first(where: { !$0.isClosed }),
           let window = open.window {
            let front = window.tabGroup?.selectedWindow ?? window
            // Connecting, or brought forward with its panes still being looked at: once is enough.
            if ownedControllers(of: window).contains(where: busy.contains) {
                windows.show(front)
                return nil
            }
            if let current, (window.tabGroup?.windows ?? [window]).contains(current) {
                replacing = current
            } else {
                return bringForward(front, of: workspace)
            }
        }
        // Chosen again while its folders are looked at: it opens once.
        if !workspace.name.isEmpty { guard planning.insert(workspace.name).inserted else { return nil } }
        let replaces = replacing != nil
        return Task { [weak replacing] in
            let plan = await plan(workspace)
            planning.remove(workspace.name)
            // The window it was to replace closed meanwhile: nothing changes.
            if replaces, replacing.map(ownedControllers(of:))?.isEmpty != false { return }
            openPlanned(plan, of: workspace, replacing: replacing)
        }
    }

    private func openPlanned(_ plan: WorkspacePlan, of workspace: Workspace, replacing: NSWindow?) {
        guard !plan.tabs.isEmpty else {
            let alert = NSAlert()
            alert.messageText = String(localized: "None of the folders in “\(workspace.name)” are there anymore")
            alert.informativeText = Self.list(plan.missing)
            alert.addButton(withTitle: String(localized: "OK"))
            alert.addButton(withTitle: String(localized: "Delete Workspace"))
            if alert.runModal() == .alertSecondButtonReturn { confirmDelete(workspace.name, in: nil) }
            return
        }
        let old = replacing.map { ownedControllers(of: $0) } ?? []
        let frame = replacing.map { ($0.tabGroup?.selectedWindow ?? $0).frame }
        let controllers = openWindows(plan, name: workspace.name)
        guard !controllers.isEmpty else { return }
        old.forEach { $0.workspaceName = nil }
        if let frame { controllers.first?.window?.setFrame(frame, display: false) }
        if let shown = controllers.first?.window { windows.show(shown) }
        // After this click (or menu choice) is done with the window it came from.
        DispatchQueue.main.async { old.forEach { $0.window?.close() } }
        connect(controllers, of: workspace, missing: plan.missing, offline: plan.offline)
    }

    /// Its window, open elsewhere, to the front; panes still waiting get another go.
    private func bringForward(_ window: NSWindow, of workspace: Workspace) -> Task<Void, Never> {
        windows.show(window)
        let tabs = ownedControllers(of: window).map(HeldTab.init)
        // Panes still waiting: a disk plugged in since shows its folder; a share is connected again.
        let panes = tabs.compactMap(\.controller).flatMap { controller in
            controller.waitingPanes.filter { $0.folder.mountPoint == nil }.map {
                WaitingPane(controller: controller, pane: $0.pane, folder: $0.folder, path: $0.folder.path)
            }
        }
        for tab in tabs { tab.controller.map(busy.add) }
        return Task {
            // All at once, each pane shown as its folder answers; one not there yet, or that doesn't answer in time,
            // keeps waiting.
            await answers(Set(panes.map(\.path)), arrived: { path, there in _ = Self.settle(panes, path, there: there) })
            for tab in tabs { tab.controller.map(busy.remove) }
            let open = tabs.compactMap(\.controller).filter { !$0.isClosed }
            if open.contains(where: { !$0.waitingShares.isEmpty || $0.waitingPanes.contains { $0.folder.server != nil } }) {
                connect(open, of: workspace, missing: [], offline: [])
            }
        }
    }

    /// Held weakly while its folders are read: a read may never return.
    private struct HeldTab {
        weak var controller: BrowserWindowController?
    }

    /// A tab waiting for `folder`, read now at `path` (a share's, where it's mounted now). The tab itself, not its
    /// place: it may be moved or closed while its folder is read, and a closed one is let go.
    private struct WaitingPane {
        weak var controller: BrowserWindowController?
        weak var pane: Pane?
        let folder: WaitingFolder
        let path: String
    }

    /// Shows each of `panes` still waiting at `path` once it's there; gives those it isn't there for.
    private static func settle(_ panes: [WaitingPane], _ path: String, there: Bool?) -> [WaitingPane] {
        var gone: [WaitingPane] = []
        for waiting in panes where waiting.path == path {
            guard let there, let controller = waiting.controller, let pane = waiting.pane,
                  isWaiting(pane, in: controller, for: waiting.folder) else { continue }
            if there {
                controller.navigatePane(pane, to: URL(filePath: path, directoryHint: .isDirectory), mode: waiting.folder.mode)
            } else {
                gone.append(waiting)
            }
        }
        return gone
    }

    /// Whether `pane` is still one of `controller`'s tabs and waits for `folder`: not once it was closed, or went elsewhere.
    private static func isWaiting(_ pane: Pane, in controller: BrowserWindowController, for folder: WaitingFolder) -> Bool {
        !controller.isClosed && controller.allPanes.contains { $0 === pane } && pane.waiting == folder
    }

    /// One window with a tab per planned tab, in order. Panes whose folder can't be shown yet start at Home and wait
    /// for it (see `WaitingFolder`).
    @discardableResult
    func openWindows(_ plan: WorkspacePlan, name: String) -> [BrowserWindowController] {
        guard let services else { return [] }
        var controllers: [BrowserWindowController] = []
        for tab in plan.tabs where !tab.isEmpty {
            let location = tab[0].waiting == nil && !tab[0].path.isEmpty ? URL(filePath: tab[0].path, directoryHint: .isDirectory) : Places.home
            let second = tab.count > 1 ? (tab[1].waiting == nil && !tab[1].path.isEmpty ? URL(filePath: tab[1].path, directoryHint: .isDirectory) : Places.home) : nil
            // Each tab goes after the one before, so they keep their order.
            let opened = if let previous = controllers.last {
                windows.openTab(at: location, in: previous, secondPane: second, frame: plan.frame)
            } else {
                windows.openWindow(at: location, secondPane: second, services: services, frame: plan.frame)
            }
            guard let controller = opened,
                  controller.services === services, !controller.isClosed, controller.window != nil else {
                controllers.forEach { $0.window?.close() }
                return []
            }
            controller.applyModes(tab.map { $0.waiting == nil ? $0.mode : nil })
            for (pane, planned) in zip(controller.panes, tab) {
                if let waiting = planned.waiting { controller.wait(pane, for: waiting) }
            }
            controller.workspaceName = name.isEmpty ? nil : name
            controller.restoreNavigation(tab)
            for (side, planned) in tab.enumerated() { controller.restoreBackgroundTabs(planned, inSide: side) }
            controllers.append(controller)
        }
        let selected = plan.selectedTab.flatMap { controllers.indices.contains($0) ? controllers[$0].window : nil }
            ?? controllers.first?.window
        if let selected { windows.selectTab(selected) }
        return controllers
    }

    /// Resolve saved server paths against this workspace's owner, including copies not created yet; which folders are
    /// there is read away from the main thread, since a share that stopped answering holds each look for seconds.
    /// Each folder is looked at on a thread of its own, and for one found missing, what would explain it (its share,
    /// else its disk), all within `patience` of asking.
    func plan(_ workspace: Workspace) async -> WorkspacePlan {
        let copies = remote.copies
        var servers: [String: String] = [:]
        let paths = workspace.allPaths
        for path in paths where !path.isEmpty {
            servers[path] = copies.server(containing: URL(filePath: path, directoryHint: .isDirectory))?.server.id
        }
        let folders = Set(paths.filter { !$0.isEmpty && servers[$0] == nil })
        var found: [String: Bool] = [:]
        await answers(folders, around: { WorkspacePlan.place(explaining: $0, in: workspace) }, arrived: { path, there in
            if let there { found[path] = there }
        })
        return WorkspacePlan(workspace, answer: { found[$0] }, server: { servers[$0] })
    }

    /// Whether each of `paths` is there, handed to `arrived` as it comes: nil when its disk doesn't answer within
    /// `patience` of asking. `fresh`: paths for which a read begun before doesn't count (on a share just mounted).
    /// `around`: what else to ask about, in the time left, for a path found missing.
    private func answers(_ paths: Set<String>, fresh: Set<String> = [],
                         around: @escaping @Sendable (String) -> String? = { _ in nil },
                         arrived: (String, Bool?) -> Void) async {
        let end = ContinuousClock.now + patience
        await withTaskGroup(of: [(String, Bool?)].self) { group in
            for path in paths {
                group.addTask(operation: question(path, fresh: fresh.contains(path), around: around, until: end))
            }
            for await answered in group {
                for (path, there) in answered { arrived(path, there) }
            }
        }
    }

    /// The question for `path`, for a task group, asked away from the main actor so its being busy never uses up the
    /// time: its read's answer, or nil once `end` has passed; and, if it's missing, what `around` names by then.
    nonisolated private func question(_ path: String, fresh: Bool, around: @escaping @Sendable (String) -> String?,
                                      until end: ContinuousClock.Instant) -> @concurrent @Sendable () async -> [(String, Bool?)] {
        { [self] in
            let there = await answer(path, fresh: fresh, until: end)
            guard there == false, let place = around(path) else { return [(path, there)] }
            // Mounted or not, the kernel says at once: an empty folder left where a share was mounted isn't the share.
            // Only one that's mounted is read, and one that doesn't answer leaves the folder opened.
            guard mounts.isMounted(place) else { return [(path, there), (place, false)] }
            return [(path, there), (place, await answer(place, fresh: false, until: end))]
        }
    }

    @concurrent nonisolated private func answer(_ path: String, fresh: Bool, until end: ContinuousClock.Instant) async -> Bool? {
        let read = read(path, fresh: fresh)
        return await OwnThread.value(within: max(end - .now, .zero), otherwise: nil) { await read.value }
    }

    /// The read of whether `path` is there, on a thread of its own, shared by everyone asking while it's under way: one
    /// that never returns holds a single thread, however often its workspace is chosen.
    nonisolated private func read(_ path: String, fresh: Bool) -> Task<Bool, Never> {
        let isThere = folderIsThere, token = UUID()
        return reading.withLock { reading in
            if !fresh, let read = reading[path] { return read.task }
            let task = Task { [weak self] in
                let there = await OwnThread.run { isThere(path) }
                // Out of the shared reads as it ends, so no later question gets what it found before.
                self?.reading.withLock { if $0[path]?.token == token { $0[path] = nil } }
                return there
            }
            reading[path] = (token, task)
            return task
        }
    }

    /// Connects to the shares and servers that `controllers`' panes wait for, one at a time (macOS or ssh may ask for a
    /// name and password), with a sheet that can stop it; then shows each waiting pane's folder and says what didn't
    /// work out.
    private func connect(_ controllers: [BrowserWindowController], of workspace: Workspace, missing: [String], offline: [String]) {
        guard let browsing = services?.remoteBrowsing else { return }
        let (shares, servers) = Self.awaited(by: controllers)
        // On the tab being looked at.
        let shown = controllers.first?.window.map { $0.tabGroup?.selectedWindow ?? $0 }
        guard !shares.isEmpty || !servers.isEmpty, let window = shown, let content = window.contentViewController else {
            return report(missing: missing, offline: offline, problems: [], of: workspace, controllers: controllers)
        }
        let sheet = WorkspaceConnectController()
        content.presentAsSheet(sheet)
        controllers.forEach(busy.add)
        Task { [self] in
            defer { controllers.forEach(busy.remove) }
            let mounting = await mountShares(shares, showing: sheet)
            let connecting = await connectServers(servers, using: browsing, showing: sheet)
            let cancelled = sheet.isCancelled
            if content.presentedViewControllers?.contains(sheet) == true { content.dismiss(sheet) }
            let notFound = await showServerFolders(of: controllers, connected: connecting.connected, using: browsing)
            let gone = await showShareFolders(of: controllers, mounted: mounting.mounted, mountedNow: mounting.mountedNow)
            let problems = mounting.problems + connecting.problems + notFound
            report(missing: missing + gone, offline: offline, problems: cancelled ? [] : problems, of: workspace,
                   controllers: controllers)
        }
    }

    /// The shares (by mount point) and servers `controllers`' panes wait for.
    private static func awaited(by controllers: [BrowserWindowController]) -> (shares: [String: String], servers: [String]) {
        var shares: [String: String] = [:]
        var servers: [String] = []
        for controller in controllers {
            shares.merge(controller.waitingShares) { current, _ in current }
            for (_, folder) in controller.waitingPanes { if let id = folder.server, !servers.contains(id) { servers.append(id) } }
        }
        return (shares, servers)
    }

    /// Mounts `shares` one at a time, until the sheet is stopped: where each mount point is now, which were mounted
    /// just now, and what didn't connect.
    private func mountShares(_ shares: [String: String], showing sheet: WorkspaceConnectController) async
        -> (mounted: [String: String], mountedNow: Set<String>, problems: [String]) {
        var mounted: [String: String] = [:], mountedNow: Set<String> = []
        var problems: [String] = []
        for (mountPoint, address) in shares.sorted(by: { $0.key < $1.key }) {
            guard !sheet.isCancelled else { break }
            // Kept by Strata, but checked like a typed address: only the kinds of server Connect to Server allows.
            guard case .success(let url) = ServerConnection.url(from: address) else {
                problems.append(address)
                continue
            }
            sheet.show(ServerConnection.displayString(url))
            if let already = await ServerConnection.mounted(url) {
                mounted[mountPoint] = already.path
                continue
            }
            let request = ServerConnection.Request()
            sheet.onCancel = { request.cancel() }
            switch await ServerConnection.mount(url, request: request) {
            case .success(let at):
                mounted[mountPoint] = at.path
                mountedNow.insert(mountPoint)
            case .failure(let problem):
                problems.append(String(localized: "\(ServerConnection.displayString(url)): \(problem.message)",
                                       comment: "A server address, then why it didn't connect"))
            case nil: break
            }
        }
        return (mounted, mountedNow, problems)
    }

    /// SFTP servers and buckets, connected one at a time (ssh may ask for a password) until the sheet is stopped.
    private func connectServers(_ servers: [String], using browsing: RemoteBrowsing, showing sheet: WorkspaceConnectController) async
        -> (connected: Set<String>, problems: [String]) {
        var connected: Set<String> = []
        var problems: [String] = []
        for id in servers {
            guard !sheet.isCancelled, let server = remote.servers.server(id: id) else { continue }
            sheet.show(server.name)
            do {
                try await sheet.connect(server, using: browsing)
                connected.insert(id)
            } catch {
                if !sheet.isCancelled {
                    problems.append(Self.serverProblem(error, on: server))
                }
            }
        }
        return (connected, problems)
    }

    private static func serverProblem(_ error: Error, on server: RemoteServer) -> String {
        String(localized: "\(server.name): \(RemoteFiles.message(for: error))", comment: "A server's name, then why it didn't connect")
    }

    /// A folder that can't be opened stays in the workspace so it can be tried again.
    func showServerFolders(of controllers: [BrowserWindowController], connected: Set<String>,
                           using browsing: RemoteBrowsing) async -> [String] {
        var problems: [String] = []
        for controller in controllers where !controller.isClosed {
            let waiting = controller.waitingPanes.map {
                WaitingPane(controller: controller, pane: $0.pane, folder: $0.folder, path: $0.folder.path)
            }
            for record in waiting {
                let folder = record.folder
                guard let id = folder.server, connected.contains(id) else { continue }
                let url = URL(filePath: folder.path, directoryHint: .isDirectory)
                let result: Result<Bool, Error>
                do { result = .success(try await browsing.reveal(url)) }
                catch is CancellationError { continue }
                catch { result = .failure(error) }
                // Moved elsewhere (or closed) while that was read: left where it is now.
                guard let pane = record.pane, Self.isWaiting(pane, in: controller, for: folder),
                      let server = remote.servers.server(id: id) else { continue }
                switch result {
                case .success(true):
                    controller.navigatePane(pane, to: url, mode: folder.mode)
                case .failure(let error):
                    problems.append(Self.serverProblem(error, on: server))
                case .success(false):
                    problems.append(String(localized: "\(server.name): “\(url.lastPathComponent)” isn’t there.",
                                           comment: "A server's name, then a folder that wasn't found on it"))
                }
            }
        }
        return problems
    }

    /// Each pane waiting for a share `mounted` now shows its folder there: all at once, each pane shown as its folder
    /// answers. Reads begun before a share was mounted now don't count; one already mounted is read as it is, so a
    /// share that stopped holds one read. One that doesn't answer in time keeps waiting. Returns the folders that
    /// weren't there.
    func showShareFolders(of controllers: [BrowserWindowController], mounted: [String: String],
                          mountedNow: Set<String>) async -> [String] {
        // Tabs closed meanwhile are left alone.
        let panes = controllers.filter { !$0.isClosed }.flatMap { controller in
            controller.waitingPanes.compactMap { pane, folder -> WaitingPane? in
                guard let mountPoint = folder.mountPoint, let at = mounted[mountPoint] else { return nil }
                return WaitingPane(controller: controller, pane: pane, folder: folder,
                                   path: WorkspacePlan.path(folder.path, from: mountPoint, to: at))
            }
        }
        var gone: [String] = []
        let fresh = Set(panes.filter { $0.folder.mountPoint.map(mountedNow.contains) == true }.map(\.path))
        await answers(Set(panes.map(\.path)), fresh: fresh, arrived: { path, there in
            gone += Self.settle(panes, path, there: there).map(\.folder.path)
        })
        return gone
    }

    /// Says which folders weren't there (offering to take them out of the workspace), which are on disks that aren't
    /// connected (kept), and which shares didn't connect.
    private func report(missing: [String], offline: [String], problems: [String], of workspace: Workspace,
                               controllers: [BrowserWindowController]) {
        guard !missing.isEmpty || !offline.isEmpty || !problems.isEmpty,
              let first = controllers.first(where: { !$0.isClosed })?.window else { return }
        // On the tab being looked at.
        let window = first.tabGroup?.selectedWindow ?? first
        let alert = NSAlert()
        var sections: [String] = []
        if !missing.isEmpty {
            alert.messageText = String(localized: "Some folders in “\(workspace.name)” aren’t there anymore")
            sections.append(Self.list(missing))
        } else if !offline.isEmpty {
            alert.messageText = String(localized: "Some folders in “\(workspace.name)” are on a disk that isn’t connected")
        } else {
            alert.messageText = String(localized: "Some servers in “\(workspace.name)” didn’t connect")
        }
        if !offline.isEmpty {
            sections.append(Self.list(offline) + "\n" + String(localized: "Those panes show your home folder for now. Connect the disk, then open the workspace again."))
        }
        if !problems.isEmpty { sections.append(problems.joined(separator: "\n")) }
        alert.informativeText = sections.joined(separator: "\n\n")
        alert.addButton(withTitle: String(localized: "OK"))
        let canPrune = !missing.isEmpty && !workspace.name.isEmpty && named(workspace.name) != nil
        if canPrune { alert.addButton(withTitle: String(localized: "Remove from Workspace", comment: "Button: take the missing folders out of the saved workspace")) }
        alert.beginSheetModal(for: window) { [self] response in
            MainActor.assumeIsolated {
                guard canPrune, response == .alertSecondButtonReturn, let saved = named(workspace.name) else { return }
                let gone = Set(missing)
                var others = all.filter { $0.name != saved.name }
                others.append(saved.removing(gone))
                all = others
                // Panes still kept for those folders let them go too.
                for controller in controllers where !controller.isClosed {
                    for (pane, folder) in controller.waitingPanes where gone.contains(folder.path) { controller.stopWaiting(pane) }
                }
            }
        }
    }

    /// Folders as a short list: a few, then how many more.
    private static func list(_ paths: [String]) -> String {
        let nonEmpty = paths.filter { !$0.isEmpty }
        let shown = nonEmpty.prefix(5).map { Format.tildePath(URL(filePath: $0, directoryHint: .isDirectory)) }
        var lines = shown
        if nonEmpty.count > shown.count { lines.append(String(localized: "and \(nonEmpty.count - shown.count) more", comment: "plural")) }
        return lines.joined(separator: "\n")
    }

    /// "3 tabs · Dual pane", for menus and the palette.
    static func summary(_ workspace: Workspace) -> String {
        var parts = [String(localized: "\(workspace.tabs.count) tabs", comment: "plural")]
        if workspace.isDualPane { parts.append(String(localized: "Dual Pane")) }
        return parts.joined(separator: " · ")
    }

    /// What a workspace's row looks like: two panes, several tabs, or one window.
    static func symbol(_ workspace: Workspace) -> String {
        workspace.isDualPane ? "rectangle.split.2x1" : workspace.tabs.count > 1 ? "rectangle.stack" : "macwindow"
    }

    /// Its tabs' folders and when it was saved, for a tooltip. Names only: nothing is read from disk (a folder may be on
    /// a share that isn't there).
    func help(_ workspace: Workspace) -> String {
        var lines = workspace.tabs.map { tab in
            tab.compactMap { path -> String? in
                guard !path.isEmpty else { return nil }
                let url = URL(filePath: path, directoryHint: .isDirectory)
                if let (server, top) = remote.copies.server(containing: url), top.lexicallyStandardized.path == url.lexicallyStandardized.path { return server.name }
                return url.lastPathComponent.isEmpty ? path : url.lastPathComponent
            }.joined(separator: "  |  ")
        }
        if let saved = workspace.saved { lines.append(String(localized: "Saved \(Format.date(saved))", comment: "Tooltip: when the workspace was saved")) }
        return lines.joined(separator: "\n")
    }
}
