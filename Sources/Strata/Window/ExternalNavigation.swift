import AppKit

/// Capture the panes before asking any disks. A later change of focus cannot redirect the request.
struct ExternalNavigation {
    nonisolated enum Placement: Sendable { case automatic, frontWindow, newWindow }

    private struct Target {
        weak var owner: BrowserWindowController?
        weak var pane: Pane?
        weak var focus: Pane?
        let isCurrent: () -> Bool
        let openingRevision: Int

        init(_ pane: Pane, in owner: BrowserWindowController) {
            self.owner = owner
            self.pane = pane
            focus = owner.pane
            isCurrent = pane.browser.currentPresentation()
            openingRevision = pane.opening.revision
        }

        func show(_ location: ExternalLocation, bringForward: Bool) -> Bool {
            guard isCurrent(), let owner, let pane, let window = owner.window,
                  owner.services.windows.selectedTab(window) === window, owner.canReceiveExternalOpen else { return false }
            let shouldFocus = bringForward && owner.pane === focus
            if shouldFocus { owner.activate(pane) }
            guard isCurrent(), owner.canReceiveExternalOpen, !Task.isCancelled else { return false }
            owner.show(location, in: pane)
            guard !owner.isClosed, owner.isOnShow(pane), !Task.isCancelled else { return false }
            if shouldFocus, owner.pane === pane {
                owner.focusList()
                if !owner.isClosed { owner.services.windows.show(window) }
            }
            return !owner.isClosed
        }
    }

    private let placement: Placement
    private let origin: Target?
    private let matches: [String: Target]
    private weak var front: BrowserWindowController?
    private let dualPane: Bool?

    init?(_ url: URL, action: ExternalLocation.Action, placement: Placement, windows: [BrowserWindowController]) {
        if placement == .frontWindow, let front = windows.first, !front.canReceiveExternalOpen { return nil }
        self.placement = placement
        front = windows.first
        dualPane = front?.isDualPane
        var matches: [String: Target] = [:]
        if action == .reveal, placement == .automatic {
            for window in windows where window.canReceiveExternalOpen {
                for pane in [window.pane] + window.panes.filter({ $0 !== window.pane }) {
                    guard let shown = pane.displayedFolder else { continue }
                    let key = PathSpelling.short(shown)
                    if matches[key] == nil { matches[key] = Target(pane, in: window) }
                }
            }
        }
        let parent = PathSpelling.short(url.deletingLastPathComponent())
        // A link followed by ".." can reach a different parent. Only the disk can decide that match.
        if !url.pathComponents.contains(".."), let match = matches[parent] {
            origin = match
        } else if placement != .newWindow, let front = windows.first, front.canReceiveExternalOpen {
            origin = Target(front.pane, in: front)
        } else {
            origin = nil
        }
        self.matches = matches
    }

    struct Plan: Sendable {
        let locations: [ExternalLocation]
        let dualPane: Bool
    }

    func start(urls: [URL], action: ExternalLocation.Action, session: WindowSession,
               reader: @escaping ExternalLocation.Reader, receive: @escaping (Result<Plan, Error>) -> Void) -> Task<Void, Never> {
        let read: @Sendable () async throws -> Plan = { [dualPane, weak session] in
            let locations = try await reader(urls, action)
            try Task.checkCancellation()
            let dual = if let dualPane { dualPane } else { await session?.lastWindowHadTwoPanes() ?? false }
            return Plan(locations: locations, dualPane: dual)
        }
        if placement == .newWindow {
            // Independent, explicit requests for new windows must all be honored.
            return Task {
                do {
                    let plan = try await read()
                    try Task.checkCancellation()
                    receive(.success(plan))
                } catch { receive(.failure(error)) }
            }
        }
        let opening = origin?.pane?.opening ?? session.firstOpening
        let work = opening.open(requiresVisibleTab: true, operation: read, receive: receive)
        if let owner = origin?.owner, owner.pane === origin?.pane { owner.refreshOpeningNotice() }
        return work
    }

    func show(_ plan: Plan, session: WindowSession,
              open: (ExternalLocation, URL?, BrowserWindows.InitialGrouping) -> Bool) -> Bool {
        guard let first = plan.locations.first else { return false }
        let primary = matches[PathSpelling.short(first.folder)] ?? origin
        let revision = origin?.pane?.opening.revision
        let sameFront = front === session.browserWindows.first
        var complete = true
        for (index, location) in plan.locations.enumerated() {
            guard !Task.isCancelled else { return false }
            let match = matches[PathSpelling.short(location.folder)]
            let target = index == 0 ? primary : (match?.pane === primary?.pane ? nil : match)
            if let target {
                // Only the origin owned this read. Other panes may have started their own requests meanwhile.
                let expected = target.pane === origin?.pane ? revision : target.openingRevision
                guard target.pane?.opening.revision == expected,
                      target.show(location, bringForward: index == 0 && sameFront) else {
                    if index == 0 { return false }
                    complete = false
                    continue
                }
            } else {
                let grouping: BrowserWindows.InitialGrouping = index == 0 || placement == .newWindow ? .separate : .systemPreference
                guard open(location, plan.dualPane ? location.folder : nil, grouping) else { return false }
            }
        }
        return complete
    }
}

private extension BrowserWindowController {
    var canReceiveExternalOpen: Bool {
        canChangeTabs && !panes.contains { $0.browser.inlineRename.isEditing }
    }

    func show(_ location: ExternalLocation, in pane: Pane) {
        let browser = pane.browser
        if let archive = location.archive {
            return browser.openArchiveAsFolder(at: archive, from: .document)
        }
        let key = PathSpelling.short(location.folder)
        if pane.displayedFolder.map(PathSpelling.short) == key {
            // A deeper column can select its own rows as soon as its read finishes. Keep the columns to its left.
            if browser.directory.map(PathSpelling.short) != key {
                pane.opening.cancel()
                if !location.selection.isEmpty { browser.select(location.selection) }
                return
            }
            if !location.selection.isEmpty { browser.clearFilter() }
            go(.folder(pane.location), in: pane, selection: location.selection)
        } else {
            go(.folder(location.folder), in: pane, selection: location.selection)
        }
    }
}
