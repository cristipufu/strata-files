import AppKit
import os
import StrataSupport

final class AppDelegate: NSObject, NSApplicationDelegate {
    let browserServices: BrowserServices
    private let lifecycle = Logger(subsystem: "dev.strata.app", category: "lifecycle")
    private let memoryPressure = memoryPressureLog()

    init(browserServices: BrowserServices) {
        self.browserServices = browserServices
        super.init()
    }

    deinit { memoryPressure.cancel() }

    private lazy var recoveryMaintenance = RecoveryMaintenance(recovery: browserServices.transfers.history.recovery)
    let undoManager = UndoManager()
    private lazy var shortcutsWindow = ShortcutsWindowController(store: browserServices.shortcuts)
    private lazy var historyWindow = HistoryWindowController(history: browserServices.transfers.history,
                                                            undoManager: undoManager, frameAutosaveName: "StrataHistory")
    private lazy var shelfPanel = ShelfPanel(services: browserServices)
    private lazy var shelfPresenter = ShelfPresenter(services: browserServices, floating: .init(
        isVisible: { [unowned self] in shelfPanel.isVisible }, show: { [unowned self] in shelfPanel.show() },
        hide: { [unowned self] in shelfPanel.orderOut(nil) }), frontWindow: { [services = browserServices] in services.windowSession.browserWindows.first })
    private var windowControllers: [BrowserWindowController] = []

    func applicationWillFinishLaunching(_ notification: Notification) {
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        lifecycle.notice("Starting Strata Files \(Bundle.main.shortVersion, privacy: .public) (\(build, privacy: .public)).")
        // Before anything opens (a stratafiles:// link or `stratafiles -w` arrives before launching finishes): saved servers are
        // known, and copies a crash left are set aside (removed once launched).
        RemoteServerStore.shared.load()
        RemoteCopyStore.shared.setAsideForRemoval()
        Self.raiseFileLimit()
        registerRevealHandler()
        registerScriptingHandlers()
        let preferences = browserServices.preferences, userThemes = UserThemes.shared
        FileViewStyle.applyTheme(preferences)
        ThemeStyle.apply(preferences.colorThemeOptions(among: userThemes), windows: [])
        NotificationCenter.default.addObserver(forName: .appearanceChanged, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                FileViewStyle.applyTheme(preferences)
                ThemeStyle.apply(preferences.colorThemeOptions(among: userThemes), windows: NSApp.windows)
            }
        }
        NotificationCenter.default.addObserver(forName: .colorThemeChanged, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { ThemeStyle.apply(preferences.colorThemeOptions(among: userThemes), windows: NSApp.windows) }
        }
        // The first window is drawn in the theme as it was last known; the folder says the rest once it has been read.
        Task { await preferences.readThemes(of: userThemes) }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
                                                          object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                FileViewStyle.applyTheme(preferences)
                ThemeStyle.apply(preferences.colorThemeOptions(among: userThemes), windows: NSApp.windows)
            }
        }
        let index = browserServices.index
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification,
                                                          object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { index.saveWhenIdle() }
        }
        NSApp.mainMenu = MainMenu.build()
        // Your own shortcuts (Settings ▸ Shortcuts) over the built-in ones.
        if let menu = NSApp.mainMenu { browserServices.shortcuts.install(menu) }
    }

    /// macOS starts apps with room for 256 open files; folder watchers (lists, columns, folder trees), the index and
    /// copies all hold some. Raised as far as the system allows, to a sensible ceiling.
    private static func raiseFileLimit() {
        var limit = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &limit) == 0 else { return }
        let wanted = min(limit.rlim_max, 8192)
        guard limit.rlim_cur < wanted else { return }
        limit.rlim_cur = wanted
        setrlimit(RLIMIT_NOFILE, &limit)
    }

    private var welcome: WelcomeSheetController?
    /// Until the first windows are decided: files, folders and workspaces opened meanwhile (AppKit hands them over
    /// before launch is done) are what's shown, so the last session isn't reopened over them.
    private var launching = true
    private var openedAtLaunch = false

    /// Strata ▸ Check for Updates….
    @objc func checkForUpdates(_ sender: Any?) {
        Updates.shared.checkNow(sender)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        #if DEBUG
        MainThreadWatchdog.start()
        #endif
        // Starts Sparkle (in a release build): background checks if allowed, and Check for Updates….
        _ = Updates.shared
        Task { [services = browserServices] in
            do { try await services.transfers.restoreUploads(files: services.remote.files) }
            catch { NSLog("Could not read the interrupted upload queue (error %ld).", (error as NSError).code) }
        }
        recoveryMaintenance.start()
        browserServices.index.start()
        ContainerStore.shared.start()
        ProjectEditors.warm()
        browserServices.startContentIndexing()
        // Archives opened as folders and not looked at for a day; containers' and servers' files left by a crash.
        ContainerCopyStore.shared.setAsideForRemoval()
        DispatchQueue.global(qos: .utility).async {
            ArchiveCache.prune()
            ContainerCopyStore.shared.removeSetAside()
            RemoteCopyStore.shared.removeSetAside()
            CopyProviders.live.removeClipboardStaging()
        }
        DockSearch.shared.apply(enabled: browserServices.preferences.dockSearch)
        Task { [weak self] in await self?.openFirstWindows() }
    }

    /// What was opened at launch, else the last session's windows, else one at the start location.
    func openFirstWindows() async {
        guard !openedAtLaunch, windowControllers.isEmpty else {
            launching = false
            return presentWelcome()
        }
        await browserServices.windowSession.reopen()?.value
        launching = false
        presentWelcome()
    }

    /// Where the welcome goes, of `windows` front to back: the first one shown and free, else the first free one. One
    /// asking something in a sheet is never given it: a sheet waiting behind another can't be ended.
    static func welcomeHost<Window>(_ windows: [Window], isShown: (Window) -> Bool, isFree: (Window) -> Bool) -> Window? {
        let free = windows.filter(isFree)
        return free.first(where: isShown) ?? free.first
    }

    /// The Full Disk Access welcome, once, on the browser window in front. With every window asking something, it's
    /// shown at the next launch.
    private func presentWelcome() {
        // An archive survey may need its own confirmation sheet as soon as the worker answers.
        let ours = windowControllers.filter { controller in
            !controller.isClosed && controller.services === browserServices
                && controller.panes.allSatisfy { $0.browser.fetches.origin != .document }
        }
        let inFront = NSApp.orderedWindows.compactMap { window in ours.first { $0.window === window } }
        guard welcome == nil, !browserServices.preferences.defaults.bool(forKey: "welcomeShown"), !Privacy.hasFullDiskAccess,
              let window = Self.welcomeHost(inFront + ours, isShown: { $0.window?.isVisible == true },
                                            isFree: { $0.window?.attachedSheet == nil })?.window else { return }
        let sheet = WelcomeSheetController(preferences: browserServices.preferences)
        sheet.onGranted = { [weak self] in self?.windowControllers.forEach { $0.privacyChanged() } }
        welcome = sheet
        sheet.present(on: window)
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        // Full Disk Access may have been switched on in Settings while we were in the background.
        let had = Privacy.hasFullDiskAccess
        Privacy.refresh()
        if Privacy.hasFullDiskAccess != had { windowControllers.forEach { $0.privacyChanged() } }
    }

    func registerRevealHandler() {
        // "Reveal in Finder" from other apps arrives as a 'misc'/'mvis' event when Strata is the file viewer.
        NSAppleEventManager.shared().setEventHandler(self, andSelector: #selector(handleReveal(_:reply:)),
                                                     forEventClass: AEEventClass(kAEMiscStandards),
                                                     andEventID: AEEventID(kAEMakeObjectsVisible))
    }

    @objc func handleReveal(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard let list = event.paramDescriptor(forKeyword: keyDirectObject) else { return }
        if list.descriptorType == typeAEList {
            let urls = (0..<list.numberOfItems).compactMap { list.atIndex($0 + 1)?.fileURLValue }
            revealInStrata(urls)
        } else if let url = list.fileURLValue {
            revealInStrata([url])
        }
    }

    @discardableResult
    func showFolder(_ folder: URL) -> Task<Void, Never> { navigate([folder], action: .showFolder) }

    @discardableResult
    func revealInStrata(_ urls: [URL]) -> Task<Void, Never> { navigate(urls, action: .reveal) }

    @discardableResult
    func openFiles(_ files: [URL], reader: @escaping ExternalLocation.Reader = ExternalLocation.read) -> Task<Void, Never> {
        navigate(files, action: .open, reader: reader)
    }

    @discardableResult
    func navigate(_ urls: [URL], action: ExternalLocation.Action, placement: ExternalNavigation.Placement = .automatic,
                  reader: @escaping ExternalLocation.Reader = ExternalLocation.read,
                  completion: @escaping (Result<Void, Error>) -> Void = { _ in }) -> Task<Void, Never> {
        guard let first = urls.first, first.isFileURL else { return Task {} }
        let session = browserServices.windowSession
        guard let navigation = ExternalNavigation(first, action: action, placement: placement, windows: session.browserWindows) else {
            completion(.failure(CancellationError()))
            return Task {}
        }
        if launching { openedAtLaunch = true }
        session.cancelRestoration()
        let work = navigation.start(urls: urls, action: action, session: session, reader: reader) { [weak self] result in
            guard let self else { return }
            do {
                let plan = try result.get()
                let shown = navigation.show(plan, session: browserServices.windowSession) { location, second, grouping in
                    !self.openWindow(showing: location, secondPane: second, services: browserServices, frame: nil, grouping: grouping).isClosed
                }
                guard shown else { throw CancellationError() }
                presentWelcome()
                completion(.success(()))
            } catch { completion(.failure(error)) }
        }
        // Activate while handling the incoming event. A later disk reply mustn't take focus back.
        browserServices.windows.activate()
        return work
    }

    func withFrontController(_ action: @escaping (BrowserWindowController) -> Void) {
        let session = browserServices.windowSession
        if let front = session.browserWindows.first, let window = front.window {
            browserServices.windows.show(window)
            if !front.isClosed { action(front) }
            return
        }
        if launching { openedAtLaunch = true }
        session.cancelRestoration()
        let start = WindowStart(services: browserServices)
        session.firstOpening.open(operation: { await start.location() }) { [weak self] result in
            guard let self, case .success(let location) = result else { return }
            let controller = openWindow(at: location)
            if !controller.isClosed { action(controller) }
            presentWelcome()
        }
    }

    /// Search, workspace and command links. File links travel with the other file URLs in the same event.
    private func handle(_ url: URL) {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let value = { (name: String) in items.first { $0.name == name }?.value }
        // A workspace opens its own window, once its folders are looked at: at launch it's what's shown, not the last
        // session.
        if url.host == "workspace" {
            guard let name = value("name") else { return }
            browserServices.windows.activate()
            guard let workspace = browserServices.workspaces.named(name) else { return noSuchWorkspace() }
            if launching { openedAtLaunch = true }
            // Nothing to wait for when it's already being opened: that opening ends launch.
            guard let opening = browserServices.workspaces.open(workspace) else { return }
            let atLaunch = launching
            Task { [weak self] in
                await opening.value
                // None of its folders there (it said so): launch still ends with a window.
                guard let self else { return }
                if atLaunch, windowControllers.isEmpty { withFrontController { _ in } }
                presentWelcome()
            }
            return
        }
        switch url.host {
        case "search":
            guard let query = value("q") else { return }
            let scope = value("in").flatMap { $0.isEmpty ? nil : URL(filePath: $0, directoryHint: .isDirectory) }
            withFrontController { $0.search(query, in: scope) }
        case "recents":
            withFrontController { $0.goRecents(nil) }
        case "duplicates":
            withFrontController { $0.showDuplicates() }
        case "shortcuts":
            showShortcuts(nil)
            return
        default:
            return
        }
        browserServices.windows.activate()
    }

    /// The name came from a link (or the command line): it isn't repeated back, and nothing blocks.
    private func noSuchWorkspace() {
        let alert = NSAlert()
        alert.messageText = String(localized: "There’s no workspace with that name")
        alert.informativeText = String(localized: "Your workspaces are in the sidebar and in Window ▸ Workspaces.")
        if let window = NSApp.keyWindow ?? windowControllers.first?.window {
            alert.beginSheetModal(for: window)
        } else {
            Sounds.beep()
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        var files: [URL] = []
        var documents = IndexSet()
        for url in urls {
            if url.isFileURL {
                documents.insert(files.count)
                files.append(url)
            } else if StrataLink.accepts(url) {
                if url.host != "open" { handle(url); continue }
                files.append(contentsOf: StrataLink.files(in: url))
            }
        }
        if !files.isEmpty { navigate(files, action: .openDocuments(at: documents)) }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // Strata's own windows, not the search box in the Dock (which is always showing).
        if !launching { browserServices.windowSession.reopen() }
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        browserServices.transfers.shouldTerminate(sender)
    }

    func applicationWillTerminate(_ notification: Notification) {
        lifecycle.notice("AppKit requested shutdown.")
        recoveryMaintenance.stop()
        browserServices.windowSession.save()
        browserServices.index.saveNow()
        OperationLog.waitForWrites()
        // Containers' and servers' files don't outlive Strata: removed now, as far as two seconds allow (the rest at
        // next launch). An SFTP connection's ssh ends by itself when Strata does (its input closes).
        ContainerCopyStore.shared.setAsideForRemoval()
        RemoteCopyStore.shared.setAsideForRemoval()
        let removed = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            ContainerCopyStore.shared.removeSetAside()
            RemoteCopyStore.shared.removeSetAside()
            removed.signal()
        }
        _ = removed.wait(timeout: .now() + 2)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    @objc func toggleShelf(_ sender: Any?) {
        // A sidebar's Shelf needs a window to be seen in.
        if browserServices.preferences.shelfInSidebar, browserServices.windowSession.browserWindows.isEmpty { return showShelfInWindow() }
        shelfPresenter.toggle()
    }

    @objc func showShelf(_ sender: Any?) { shelfPresenter.show() }

    @objc func showShelfInSidebar(_ sender: Any?) {
        shelfPresenter.move(toSidebar: true)
        if browserServices.windowSession.browserWindows.isEmpty { showShelfInWindow() }
    }

    @objc func showShelfInFloatingWindow(_ sender: Any?) { shelfPresenter.move(toSidebar: false) }

    private func showShelfInWindow() {
        withFrontController { [shelfPresenter] _ in shelfPresenter.show() }
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(toggleShelf(_:)) { item.state = shelfPresenter.isShown ? .on : .off }
        if item.action == #selector(checkForUpdates(_:)) { return Updates.shared.canCheck }
        return true
    }

    func openBrowser(at url: URL, secondPane: URL?, placement: BrowserWindows.Placement, frame: SavedWindowFrame?) -> BrowserWindowController? {
        switch placement {
        case .separateWindow: openWindow(at: url, secondPane: secondPane, services: placement.services, frame: frame)
        case .tab(let parent): openTab(at: url, in: parent, secondPane: secondPane, frame: frame)
        }
    }

    @discardableResult
    func openWindow(at url: URL, secondPane: URL? = nil, services: BrowserServices? = nil,
                    frame: SavedWindowFrame? = nil) -> BrowserWindowController {
        openWindow(showing: ExternalLocation(folder: url), secondPane: secondPane, services: services ?? browserServices,
                   frame: frame, grouping: .separate)
    }

    private func openWindow(showing location: ExternalLocation, secondPane: URL?, services: BrowserServices,
                            frame: SavedWindowFrame?, grouping: BrowserWindows.InitialGrouping) -> BrowserWindowController {
        let controller = makeBrowser(at: location.folder, selection: location.selection, secondPane: secondPane,
                                     services: services, frame: frame)
        if !controller.isClosed, let archive = location.archive {
            controller.browser.openArchiveAsFolder(at: archive, from: .document)
        }
        show(controller, cascade: frame == nil, grouping: grouping)
        return controller
    }

    private func show(_ controller: BrowserWindowController, cascade: Bool, grouping: BrowserWindows.InitialGrouping) {
        guard !controller.isClosed, let window = controller.window else { return }
        if cascade, let key = NSApp.keyWindow {
            window.setFrameTopLeftPoint(window.cascadeTopLeft(from: NSPoint(x: key.frame.minX, y: key.frame.maxY)))
        }
        guard !controller.isClosed else { return }
        controller.services.windows.showNewWindow(window, grouping)
    }

    func openTab(at url: URL, in parent: BrowserWindowController, secondPane: URL? = nil, frame: SavedWindowFrame? = nil) -> BrowserWindowController? {
        guard !parent.isClosed, let parentWindow = parent.window else { return nil }
        let controller = makeBrowser(at: url, selection: [], secondPane: secondPane, services: parent.services, frame: frame)
        guard !controller.isClosed else { return nil }
        guard !parent.isClosed, parent.window === parentWindow, let window = controller.window else {
            controller.close()
            return nil
        }
        parentWindow.addTabbedWindow(window, ordered: .above)
        guard !controller.isClosed else { return nil }
        parent.services.windows.show(window)
        return controller
    }

    private func makeBrowser(at url: URL, selection: [URL], secondPane: URL?, services: BrowserServices,
                             frame: SavedWindowFrame?) -> BrowserWindowController {
        let controller = BrowserWindowController(location: url, selection: selection, secondPane: secondPane, services: services, frame: frame)
        guard !controller.isClosed else { return controller }
        windowControllers.append(controller)
        controller.onClose = { [weak self, weak controller] in
            guard let self else { return }
            windowControllers.removeAll { $0 === controller }
            // The welcome goes with its window. It's shown again once the windows closing together have closed, on one
            // still open; with none left, at the next launch.
            if let welcome, welcome.parent == nil || welcome.parent === controller?.window {
                welcome.withdraw()
                self.welcome = nil
                DispatchQueue.main.async { [weak self] in self?.presentWelcome() }
            }
        }
        return controller
    }

    @objc func showShortcuts(_ sender: Any?) {
        shortcutsWindow.show()
    }

    @objc func showSettings(_ sender: Any?) {
        SettingsWindowController.shared.show()
    }

    @objc func showHistory(_ sender: Any?) {
        historyWindow.showWindow(nil)
    }

    @objc func newWindow(_ sender: Any?) {
        newWindow(from: browserServices.windowSession.browserWindows.first)
    }

    @discardableResult
    func newWindow(from current: BrowserWindowController?) -> Task<Void, Never>? {
        browserServices.windowSession.openNewWindow(from: current)
    }

    private lazy var dockMenu = DockMenu(favorites: {
        Places.favorites(preferences: BrowserServices.shared.preferences, checks: BrowserServices.shared.places)
    }, newWindow: { [weak self] in
        self?.newWindow(nil)
        self?.browserServices.windows.activate()
    }, recents: { [weak self] in
        self?.withFrontController { $0.goRecents(nil) }
        self?.browserServices.windows.activate()
    }, openFolder: { [weak self] in
        self?.showFolder($0)
    })

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? { dockMenu.build() }
}

// Makes `validateMenuItem` reachable (it shows the Shelf's state in the Window menu).
extension AppDelegate: NSMenuItemValidation {}

private extension AppDelegate {
    // Record pressure once for the process, even if the main thread is busy or several thumbnail caches are active.
    nonisolated static func memoryPressureLog() -> DispatchSourceMemoryPressure {
        let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global(qos: .utility))
        let log = Logger(subsystem: "dev.strata.app", category: "memory")
        pressure.setEventHandler { [weak pressure] in
            guard let pressure else { return }
            let level = pressure.data.contains(.critical) ? "critical" : "warning"
            var usage = rusage()
            if getrusage(RUSAGE_SELF, &usage) == 0 {
                log.notice("System memory pressure \(level, privacy: .public). Peak resident size \(usage.ru_maxrss / (1 << 20)) MiB.")
            } else {
                log.notice("System memory pressure \(level, privacy: .public).")
            }
        }
        pressure.activate()
        return pressure
    }
}
