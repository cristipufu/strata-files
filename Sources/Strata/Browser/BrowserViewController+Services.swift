import AppKit

extension NSView {
    /// AppKit can leave the old responder in place when an editor refuses to resign.
    func focusForFileContextMenu() -> Bool {
        guard let window else { return false }
        return window.makeFirstResponder(self) && window.firstResponder === self
    }

    /// Treats a Control-click as a right click. AppKit asks only the view hit for a menu, such as an item's icon, which
    /// has none, and then passes the click up as an ordinary one.
    func handlesControlClick(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.contains(.control) else { return false }
        rightMouseDown(with: event)
        return true
    }
}

extension BrowserViewController {
    fileprivate var acceptsFileServices: Bool {
        guard !isLoadingFolder, let window = viewIfLoaded?.window as? BrowserWindow,
              let owner = window.windowController as? BrowserWindowController, !owner.isClosed,
              owner.browser === self, window.firstResponder === focusView else { return false }
        return true
    }

    override func validRequestor(forSendType sendType: NSPasteboard.PasteboardType?,
                                 returnType: NSPasteboard.PasteboardType?) -> Any? {
        if sendType == .fileURL, returnType == nil, acceptsFileServices,
           let request = services.fileServiceMenus.request(for: self) { return request }
        return super.validRequestor(forSendType: sendType, returnType: returnType)
    }
}

/// A Services handoff belongs to the exact selection AppKit validated. The request can outlive its menu and pane.
@MainActor final class FileServiceRequest: NSObject, NSServicesMenuRequestor {
    private let target: BrowserViewController.SelectionTarget

    init(_ target: BrowserViewController.SelectionTarget) { self.target = target }

    func isAvailable(in browser: BrowserViewController) -> Bool {
        browser.acceptsFileServices && !target.urls.isEmpty && target.matches(browser)
            && !target.urls.contains(where: browser.isReadOnlyCopy)
    }

    func writeSelection(to board: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool {
        guard types.contains(.fileURL), let browser = target.browser, isAvailable(in: browser) else { return false }
        board.clearContents()
        return board.writeObjects(target.urls as [NSURL])
    }
}
