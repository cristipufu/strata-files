import AppKit
@testable import Strata
@testable import StrataModel

/// Exercises the app's own window factory and navigation without putting a window on screen.
@MainActor final class NavigationFixture {
    let tree: TestTree
    let before: [String]
    let environment: PreviewEnvironment
    let delegate: AppDelegate
    let windows = Windows()

    final class Windows {
        weak var delegate: AppDelegate?
        var controllers: [BrowserWindowController] = []
        var grouping: [BrowserWindows.InitialGrouping] = []
        var shown: [NSWindow] = []
        var activations = 0
        var primaryScreenTop: CGFloat? = RecordingWindows.availableFrame.maxY
        var alerts: [(message: String, detail: String, window: NSWindow?)] = []

        var boundary: BrowserWindows {
            var windows = BrowserWindows.headless
            windows.controllers = { [weak self] in self?.controllers ?? [] }
            windows.primaryScreenTop = { [weak self] in self?.primaryScreenTop }
            windows.alert = { [weak self] alert, window, reply in
                self?.alerts.append((alert.messageText, alert.informativeText, window))
                reply(.cancel)
            }
            windows.present = { [weak self] folder, second, placement, frame in
                self?.delegate?.openBrowser(at: folder, secondPane: second, placement: placement, frame: frame)
            }
            windows.showNewWindow = { [weak self] window, grouping in
                guard let self, let controller = window.windowController as? BrowserWindowController else { return }
                controllers.append(controller)
                self.grouping.append(grouping)
            }
            windows.activate = { [weak self] in self?.activations += 1 }
            windows.show = { [weak self] window in self?.shown.append(window) }
            return windows
        }
    }

    var controllers: [BrowserWindowController] { windows.controllers }

    init(previousSession: Workspace? = nil, reader: DirectoryReader? = nil) throws {
        tree = try TestTree("one/file.txt", "one/second.txt", "one/two/nested.txt", "other/note.txt", "last/")
        environment = try PreviewEnvironment(tree, reader: reader, windows: windows.boundary)
        before = tree.snapshot()
        environment.preferences.reopenWindows = false
        environment.defaults.set(true, forKey: "welcomeShown")
        if let previousSession {
            environment.defaults.set(SessionStorage.encode([previousSession]), forKey: "lastSession")
        }
        delegate = AppDelegate(browserServices: environment.services)
        windows.delegate = delegate
    }

    func columns(in browser: BrowserViewController) -> [ColumnPane] {
        func panes(in view: NSView) -> [ColumnPane] {
            (view as? ColumnPane).map { [$0] } ?? view.subviews.flatMap { panes(in: $0) }
        }
        return panes(in: browser.columns.view)
    }

    func settle() async {
        for controller in controllers where !controller.isClosed {
            for pane in controller.allPanes { await pane.browser.directoryReads.task?.value }
        }
    }

    func close() {
        for controller in controllers where !controller.isClosed {
            controller.allPanes.forEach { $0.stopBackgroundWork() }
            controller.close()
            controller.window?.contentViewController = nil
        }
    }
}
