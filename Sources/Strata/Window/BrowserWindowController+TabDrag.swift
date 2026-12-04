import AppKit

/// The tab a strip is dragging, named by a token only this window knows.
struct PaneTabDrag {
    let token: String
    weak var tab: Pane?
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
