import AppKit

/// The tab a strip is dragging, named by a token only this window knows.
struct PaneTabDrag {
    let token: String
    weak var tab: Pane?
}

/// Resolved afresh on each drag update and on release. The receiving browser owns pending disk checks,
/// including cancellation if the tab closes or navigates away before they finish.
struct PaneTabFileDrop {
    private weak var browser: BrowserViewController?
    private let urls: [URL]
    let folder: URL
    let revision: Int
    let operation: NSDragOperation

    init?(_ info: NSDraggingInfo, on tab: Pane) {
        let browser = tab.browser
        guard tab.deferred == nil, browser.isLoaded, !browser.isLoadingFolder, browser.loadError == nil, !browser.isAtBucketDirectory,
              let folder = tab.displayedFolder, !Trash.isTrash(folder) else { return nil }
        self.init(info, into: folder, receiver: browser)
    }

    init?(_ info: NSDraggingInfo, into folder: URL, receiver browser: BrowserViewController) {
        revision = browser.navigationRevision
        let copies = browser.services.copies
        let urls = FileDrop.urls(info, copies: copies)
        guard !urls.isEmpty || FileDrop.promises(info, copies: copies) else { return nil }
        self.browser = browser
        self.urls = urls
        self.folder = folder
        operation = FileDrop.operation(urls, into: folder, info: info, copies: copies)
        guard revision == browser.navigationRevision else { return nil }
    }

    func accept(_ info: NSDraggingInfo) -> Bool {
        guard let browser, revision == browser.navigationRevision, !operation.isEmpty else { return false }
        return browser.receiveFileDrop(urls, into: folder, info: info)
    }
}

extension BrowserWindowController {
    /// A token naming `pane` for the drag that starts now; it stays valid until the next drag starts.
    func dragToken(for pane: Pane) -> String {
        let token = UUID().uuidString
        tabDrag = PaneTabDrag(token: token, tab: pane)
        return token
    }

    /// Carries out a tab drop on `side` at the gap `position`. Only the tab this window's current drag named, and
    /// only while it still belongs to the window, is moved.
    @discardableResult
    func dropTab(token: String, onSide side: Int, at position: Int) -> Bool {
        guard let drag = tabDrag, drag.token == token, let tab = drag.tab, sides.indices.contains(side),
              let source = self.side(of: tab), let index = sides[source].tabs.firstIndex(where: { $0 === tab }) else {
            return false
        }
        switch PaneTabDrop.decision(source: (source, index, sides[source].tabs.count), targetSide: side,
                                    position: position, targetCount: sides[side].tabs.count) {
        case .reorder(let to): return reorderTab(tab, to: to)
        case .move(let to): return moveTab(tab, toSide: side, at: to)
        case .refuse: return false
        }
    }
}
