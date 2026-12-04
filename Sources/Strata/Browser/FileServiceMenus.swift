import AppKit

/// AppKit asks the responder chain for Services both while tracking a menu and when dispatching its chosen item.
/// Keep the contextual selection in both phases. The application menu starts with the focused pane's current selection.
@MainActor final class FileServiceMenus: NSObject, NSMenuDelegate {
    private nonisolated final class ContextMenu: NSMenu {
        @MainActor var request: FileServiceRequest?
    }

    private weak var tracking: ContextMenu?
    private var dispatches: [(source: NSMenu, menu: ContextMenu)] = []

    override init() {
        super.init()
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(willSend), name: NSMenu.willSendActionNotification, object: nil)
        center.addObserver(self, selector: #selector(didSend), name: NSMenu.didSendActionNotification, object: nil)
    }

    isolated deinit { NotificationCenter.default.removeObserver(self) }

    func menu(for target: BrowserViewController.SelectionTarget) -> NSMenu {
        let menu = ContextMenu(title: "")
        menu.request = FileServiceRequest(target)
        menu.delegate = self
        return menu
    }

    func request(for browser: BrowserViewController) -> FileServiceRequest? {
        let request: FileServiceRequest
        if let menu = dispatches.last?.menu ?? tracking {
            guard let captured = menu.request else { return nil }
            request = captured
        } else {
            request = FileServiceRequest(.init(browser: browser, urls: browser.selectedURLs))
        }
        return request.isAvailable(in: browser) ? request : nil
    }

    func menuWillOpen(_ menu: NSMenu) { tracking = menu as? ContextMenu }

    func menuDidClose(_ menu: NSMenu) {
        if tracking === menu { tracking = nil }
    }

    @objc private func willSend(_ notification: Notification) {
        guard let source = notification.object as? NSMenu else { return }
        var ancestor: NSMenu? = source
        while let menu = ancestor {
            if let context = menu as? ContextMenu, context.delegate === self {
                dispatches.append((source, context))
                return
            }
            ancestor = menu.supermenu
        }
    }

    @objc private func didSend(_ notification: Notification) {
        if let source = notification.object as? NSMenu, dispatches.last?.source === source {
            dispatches.removeLast()
        }
    }
}
