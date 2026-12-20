import AppKit
import Quartz

/// Window creation stays at the application boundary. Workspaces supply their owner; AppKit still presents and tabs
/// production windows, while headless tests can create unshown controllers without borrowing the app delegate.
struct BrowserWindows {
    enum InitialGrouping {
        case separate, systemPreference

        func present(_ window: NSWindow, using show: (NSWindow) -> Void) {
            if self == .separate {
                // AppKit lazily creates the window's own group. Establish it before presentation,
                // when AppKit would otherwise choose a group using the macOS tab preference.
                _ = window.tabGroup
            }
            show(window)
        }
    }

    enum Placement {
        case separateWindow(BrowserServices)
        case tab(after: BrowserWindowController)

        var services: BrowserServices {
            switch self {
            case .separateWindow(let services): services
            case .tab(let parent): parent.services
            }
        }
    }

    typealias Sheet = (NSAlert, NSWindow, @escaping (NSApplication.ModalResponse) -> Void) -> Void
    typealias Alert = (NSAlert, NSWindow?, @escaping (NSApplication.ModalResponse) -> Void) -> Void

    var acceptsFileCommands: (NSWindow) -> Bool = { $0.isKeyWindow && NSApp.modalWindow == nil }
    var controllers: () -> [BrowserWindowController]
    /// Shows an alert for a window: as its sheet when it can take one, else as a dialog. On screen only in the app.
    var alert: Alert = { FileAlerts.present($0, in: $1, then: $2) }
    /// Begins an alert as the window's sheet, after one already there. On screen only in the app.
    var sheet: Sheet = {
        $0.beginSheetModal(for: $1, completionHandler: $2)
    }
    var present: (URL, URL?, Placement, SavedWindowFrame?) -> BrowserWindowController?
    var presentSheet: (NSViewController, NSViewController) -> Void = { _, _ in }
    var preview: (NSPanel, NSView) -> Bool = { _, _ in true }
    var togglePreviewFullScreen: (NSWindow) -> Void = { _ in }
    var visibleSystemPreview: () -> QLPreviewPanel? = { nil }
    var openSystemPreview: (NSView) -> Bool = { _ in false }
    var chooseExportFolder: (NSWindow, URL?, @escaping (URL?) -> Void) -> () -> Void = { _, _, done in done(nil); return {} }
    var openFile: (URL) -> Void = { _ in }
    /// Brings a window to the front, out of the Dock if it's there: on screen only in the app, never in tests.
    var activate: () -> Void = {}
    var show: (NSWindow) -> Void = { _ in }
    var showNewWindow: (NSWindow, InitialGrouping) -> Void = { _, _ in }
    var restoreLegacyFrame: (NSWindow) -> Bool = { _ in false }
    var tabs: (NSWindow) -> [BrowserWindowController] = { window in
        (window.tabbedWindows ?? [window]).compactMap { $0.windowController as? BrowserWindowController }
    }
    var selectedTab: (NSWindow) -> NSWindow = { $0.tabGroup?.selectedWindow ?? $0 }
    var selectTab: (NSWindow) -> Void = { window in window.tabGroup?.selectedWindow = window }
    var primaryScreenTop: () -> CGFloat? = { NSScreen.screens.first?.frame.maxY }
    var frameBounds: () -> [CGRect] = {
        let screens = NSScreen.screens.map(\.visibleFrame)
        guard let main = NSScreen.main?.visibleFrame else { return screens }
        return [main] + screens.filter { $0 != main }
    }

    func openWindow(at location: URL, secondPane: URL? = nil, services: BrowserServices, frame: SavedWindowFrame? = nil) -> BrowserWindowController? {
        present(location, secondPane, .separateWindow(services), frame)
    }

    func openTab(at location: URL, in parent: BrowserWindowController, secondPane: URL? = nil, frame: SavedWindowFrame? = nil) -> BrowserWindowController? {
        guard !parent.isClosed, parent.window != nil else { return nil }
        return present(location, secondPane, .tab(after: parent), frame)
    }

    static let headless = BrowserWindows(acceptsFileCommands: { _ in true }, controllers: { [] }, present: { _, _, _, _ in nil })

    static func positionPreview(_ panel: NSPanel, from source: NSView?, requested: NSSize?) {
        let screen = source?.window?.screen ?? NSScreen.main
        let available = screen.map { panel.contentRect(forFrameRect: $0.visibleFrame).size } ?? PreviewLayout.defaultSize
        panel.contentMinSize = PreviewLayout.contentSize(PreviewLayout.minimumSize, available: available)
        panel.setContentSize(PreviewLayout.contentSize(requested, available: available))
        if let frame = screen?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: frame.midX - panel.frame.width / 2, y: frame.midY - panel.frame.height / 2))
        }
    }

    private static func presentPreview(_ panel: NSPanel, from source: NSView) -> Bool {
        guard source.window?.isVisible == true else { return false }
        panel.makeKeyAndOrderFront(nil)
        return true
    }

    static let native = BrowserWindows(
        controllers: {
            var seen = Set<ObjectIdentifier>()
            return (NSApp.orderedWindows + NSApp.windows).compactMap { window in
                guard let owner = window.windowController as? BrowserWindowController,
                      seen.insert(ObjectIdentifier(owner)).inserted else { return nil }
                return owner
            }
        },
        present: { location, second, placement, frame in
            (NSApp.delegate as? AppDelegate)?.openBrowser(at: location, secondPane: second, placement: placement, frame: frame)
        },
        presentSheet: { owner, sheet in owner.presentAsSheet(sheet) },
        preview: { panel, source in presentPreview(panel, from: source) },
        togglePreviewFullScreen: { $0.toggleFullScreen(nil) },
        visibleSystemPreview: {
            guard QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared(), panel.isVisible else { return nil }
            return panel
        },
        openSystemPreview: { source in
            guard let window = source.window, window.isVisible, window.isKeyWindow || window.isMainWindow,
                  let panel = QLPreviewPanel.shared() else { return false }
            panel.updateController()
            return presentPreview(panel, from: source)
        },
        chooseExportFolder: { window, initial, done in
            guard window.isVisible, window.attachedSheet == nil else { done(nil); return {} }
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.allowsMultipleSelection = false
            panel.canCreateDirectories = false
            panel.directoryURL = initial
            panel.prompt = String(localized: "Save a Copy")
            panel.beginSheetModal(for: window) { response in done(response == .OK ? panel.url : nil) }
            return { [weak panel] in panel?.cancel(nil) }
        },
        openFile: { NSWorkspace.shared.open($0) },
        activate: { NSApp.activate() },
        show: { window in
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        },
        showNewWindow: { window, grouping in
            grouping.present(window) { window in
                guard let browser = window.windowController as? BrowserWindowController, !browser.isClosed else { return }
                browser.showWindow(nil)
            }
        },
        restoreLegacyFrame: { $0.setFrameUsingName("StrataBrowserWindow") })
}
