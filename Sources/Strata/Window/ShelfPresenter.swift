import AppKit

/// Shows the Shelf where it was put: in a floating window, or at the bottom of every window's sidebar.
final class ShelfPresenter {
    struct FloatingWindow {
        let isVisible: () -> Bool
        let show: () -> Void
        let hide: () -> Void
    }

    private let services: BrowserServices
    private let floating: FloatingWindow
    private var preferences: Prefs { services.preferences }
    private let frontWindow: () -> BrowserWindowController?

    init(services: BrowserServices, floating: FloatingWindow, frontWindow: @escaping () -> BrowserWindowController?) {
        self.frontWindow = frontWindow
        self.services = services
        self.floating = floating
    }

    /// Whether the Shelf can be seen: a sidebar's isn't while the front window is in the Dock or hides its sidebar.
    var isShown: Bool {
        guard preferences.shelfInSidebar else { return floating.isVisible() }
        guard preferences.showsSidebarShelf, let front = frontWindow() else { return false }
        return front.split.isSidebarShown && front.window?.isMiniaturized != true
    }

    func toggle() {
        guard isShown else { return show() }
        if preferences.shelfInSidebar { preferences.showsSidebarShelf = false } else { floating.hide() }
    }

    func show() {
        guard preferences.shelfInSidebar else { return floating.show() }
        preferences.showsSidebarShelf = true
        guard let front = frontWindow() else { return }
        if let window = front.window, window.isMiniaturized { services.windows.show(window) }
        front.split.showSidebar()
    }

    func move(toSidebar: Bool) {
        preferences.shelfInSidebar = toSidebar
        if toSidebar {
            floating.hide()
            preferences.sidebarShelfCollapsed = false
        }
        show()
    }
}
