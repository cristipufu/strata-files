import AppKit

extension NSView {
    /// An editor can refuse to resign, or end editing by removing this view.
    func focusForFileContextMenu() -> Bool {
        guard let window else { return false }
        return window.makeFirstResponder(self) && self.window === window && window.firstResponder === self
    }

    /// The icon under a Control-click has no menu of its own. Its collection receives the ordinary click.
    func handlesControlClick(_ event: NSEvent) -> Bool {
        guard event.type == .leftMouseDown, event.modifierFlags.contains(.control) else { return false }
        showFileContextMenu(for: event)
        return true
    }

    /// A refused thumbnail menu must never travel up the responder chain to Gallery's preview.
    func showFileContextMenu(for event: NSEvent) {
        guard let window, window.windowNumber == event.windowNumber else { return }
        guard let menu = menu(for: event), self.window === window else { return }
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }
}
