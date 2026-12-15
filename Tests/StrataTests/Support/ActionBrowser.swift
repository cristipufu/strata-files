import AppKit
import Testing
@testable import Strata
@testable import StrataActions
@testable import StrataQueue

/// An unshown window with its own catalog, confirmation boundary and recording runner.
@MainActor final class ActionBrowser {
    final class Sheets {
        private(set) var alerts: [NSAlert] = []
        private(set) var replies: [(NSApplication.ModalResponse) -> Void] = []
        private(set) weak var window: NSWindow?

        func present(_ alert: NSAlert, window: NSWindow, reply: @escaping (NSApplication.ModalResponse) -> Void) {
            alerts.append(alert)
            self.window = window
            replies.append(reply)
        }
    }

    let sheets = Sheets()
    let recording = RecordingActions()
    let environment: IndependentEnvironment
    let controller: BrowserWindowController
    var browser: BrowserViewController { controller.browser }
    var store: CustomActionStore { environment.services.customActions }

    init(_ folder: URL, other: URL? = nil, actions: [CustomAction] = [ActionFixtures.action()],
         targets: ActionTargets = ActionFixtures.targets, runner: ActionRunner? = nil,
         directories: DirectoryReader? = nil,
         showSetting: @escaping @MainActor (SettingID) -> Void = { _ in }) async throws {
        var windows = BrowserWindows.headless
        windows.sheet = sheets.present
        environment = try IndependentEnvironment(directories: directories, windows: windows, showSetting: showSetting,
                                                 actionTargets: targets, actionRunner: runner ?? recording.runner)
        let store = environment.services.customActions
        await store.reload()
        try await store.save(actions, replacing: .empty)
        controller = BrowserWindowController(location: folder, secondPane: other, services: environment.services)
        for pane in controller.panes {
            await pane.browser.directoryReads.task?.value
            pane.browser.setMode(.list, remember: false)
        }
    }

    func close() { controller.close() }

    func submenu(in menu: NSMenu) -> NSMenu? {
        menu.items.first { $0.representedObject is CustomActionsMenu }?.submenu
    }

    func item(in browser: BrowserViewController? = nil, background: Bool = false) throws -> NSMenuItem {
        let menu = (browser ?? self.browser).makeContextMenu(background: background)
        let items = try #require(submenu(in: menu))
        return try #require(items.items.first { $0.action == #selector(BrowserViewController.runCustomAction(_:)) })
    }

    func request(_ urls: [URL]) throws -> Task<Void, Never> {
        browser.select(urls)
        let item = try item()
        browser.runCustomAction(item)
        return try #require(browser.actionSession.task)
    }

    func review(_ urls: [URL]) async throws -> (NSApplication.ModalResponse) -> Void {
        let previous = sheets.alerts.count
        try await request(urls).value
        try #require(sheets.alerts.count == previous + 1 && sheets.alerts.last?.buttons.count == 2)
        return try #require(sheets.replies.last)
    }

    func settle() async {
        await browser.actionSession.task?.value
        for job in environment.services.transfers.jobs { await job.finished() }
    }
}
