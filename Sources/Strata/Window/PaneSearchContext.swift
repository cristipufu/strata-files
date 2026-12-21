import AppKit

/// A scope button can activate its own visible search. A filter popover can only edit the search that still has focus.
struct PaneSearchContext {
    private weak var owner: BrowserWindowController?
    private weak var pane: Pane?
    private let destination: Destination
    private let revision: Int
    private let visibility: Int

    init(_ owner: BrowserWindowController, pane: Pane) {
        self.owner = owner
        self.pane = pane
        destination = pane.destination
        revision = pane.navigationRevision
        visibility = pane.browser.visibilityRevision
    }

    private var current: BrowserWindowController? {
        guard let owner, let pane, !owner.isClosed, owner.isOnShow(pane),
              owner.window?.attachedSheet == nil, owner.window?.contentViewController != nil,
              pane.navigationRevision == revision, pane.browser.visibilityRevision == visibility,
              pane.notices.bar == nil, pane.destination == destination, case .search = destination else { return nil }
        return owner
    }

    func activate() -> BrowserWindowController? {
        guard let owner = current, let pane else { return nil }
        // Clicking an AppKit button need not transfer first responder. Ending an edit can also refuse the change.
        if owner.pane !== pane {
            guard owner.window?.makeFirstResponder(pane.browser.focusView) == true else { return nil }
        }
        guard owner.pane === pane else { return nil }
        return current
    }

    func apply(_ query: String) -> Bool {
        guard let owner = current, let pane, owner.pane === pane, case .search(_, let scope) = destination else { return false }
        if query.isEmpty { owner.leaveSearch() }
        else {
            pane.navigate(to: .search(query, scope: scope))
            owner.updateChrome()
            pane.search.run()
        }
        return true
    }
}
