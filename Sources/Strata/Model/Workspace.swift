import Foundation
import StrataSupport

/// A named set of tabs, each with one or two pane folders, reopened as a window.
package nonisolated struct Workspace: Codable, Equatable, Sendable {
    package var name: String
    /// Each tab's pane folders: one, or two in dual pane.
    package var tabs: [[String]]
    /// Each tab's panes' views (`BrowserViewMode` raw values). Missing in workspaces saved before views were kept.
    package var modes: [[Int]]? = nil
    package var saved: Date? = nil
    /// The network shares its folders are on: where each was mounted, and the address that mounts it again (never with
    /// a password). Opening the workspace connects to them again.
    package var shares: [String: String]? = nil
    /// Automatic session state. Named workspaces continue to save folders and views without browsing history.
    package var navigation: [[SavedNavigation]]? = nil
    package var activePanes: [Int]? = nil
    package var selectedTab: Int? = nil
    package var frame: SavedWindowFrame? = nil
    /// Shaped like `tabs`: for each side, the tabs around the one on show (which `tabs` holds). Nil when no side has any,
    /// so a workspace without them saves exactly as before they existed.
    package var paneTabs: [[SavedPaneTabs]]? = nil

    package init(name: String, tabs: [[String]], modes: [[Int]]? = nil, saved: Date? = nil, shares: [String: String]? = nil,
                 navigation: [[SavedNavigation]]? = nil, activePanes: [Int]? = nil, selectedTab: Int? = nil,
                 paneTabs: [[SavedPaneTabs]]? = nil) {
        self.name = name
        self.tabs = tabs
        self.modes = modes
        self.saved = saved
        self.shares = shares
        self.navigation = navigation
        self.activePanes = activePanes
        self.selectedTab = selectedTab
        self.paneTabs = paneTabs
    }

    private enum CodingKeys: String, CodingKey {
        case name, tabs, modes, saved, shares, navigation, activePanes, selectedTab, frame, paneTabs
    }

    package func history(tab: Int, pane: Int) -> SavedNavigation? {
        guard let navigation, navigation.indices.contains(tab), navigation[tab].indices.contains(pane) else { return nil }
        return navigation[tab][pane]
    }

    /// A window tab's entry with another number of sides than the tab has panes can't say which side is whose: it reads
    /// as unreadable, for decoding, planning and bounding alike.
    package func backgroundTabs(tab: Int, pane: Int) -> SavedPaneTabs? {
        guard let paneTabs, paneTabs.indices.contains(tab), tabs.indices.contains(tab),
              paneTabs[tab].count == tabs[tab].count, paneTabs[tab].indices.contains(pane) else { return nil }
        return paneTabs[tab][pane]
    }

    package var allPaths: [String] {
        Array(tabs.joined()) + tabs.indices.flatMap { t in
            tabs[t].indices.flatMap { p in backgroundTabs(tab: t, pane: p).map { ($0.before + $0.after).map(\.path) } ?? [] }
        }
    }

    package func activePane(tab: Int) -> Int? {
        guard let activePanes, activePanes.indices.contains(tab) else { return nil }
        return activePanes[tab]
    }

    package var isDualPane: Bool { tabs.contains { $0.count > 1 } }

    package func mode(tab: Int, pane: Int) -> Int? {
        guard let modes, modes.indices.contains(tab), modes[tab].indices.contains(pane) else { return nil }
        return modes[tab][pane]
    }

    /// The share `path` is on (the innermost, if shares were mounted inside one another).
    package func share(for path: String) -> (mountPoint: String, address: String)? {
        shares?.filter { path == $0.key || path.hasPrefix($0.key + "/") }
            .max { $0.key.count < $1.key.count }
            .map { ($0.key, $0.value) }
    }

    /// Without the folders in `gone`: their tabs go, a pane whose folder is gone gives its place to the tab on its right,
    /// else on its left, and panes and tabs left with none go.
    package func removing(_ gone: Set<String>) -> Workspace {
        var copy = self
        var tabs: [[String]] = []
        var modes: [[Int]] = []
        var navigation: [[SavedNavigation]] = []
        var active: [Int] = []
        var paneTabs: [[SavedPaneTabs]] = []
        var keptTabs: [Int] = []
        for (t, tab) in self.tabs.enumerated() {
            var kept: [(index: Int, shown: SavedPaneTab, around: SavedPaneTabs)] = []
            for (p, path) in tab.enumerated() {
                let saved = backgroundTabs(tab: t, pane: p) ?? SavedPaneTabs()
                var around = SavedPaneTabs(before: saved.before.filter { !gone.contains($0.path) },
                                           after: saved.after.filter { !gone.contains($0.path) })
                var shown = SavedPaneTab(path: path, mode: mode(tab: t, pane: p), navigation: history(tab: t, pane: p))
                if gone.contains(path) {
                    guard let neighbour = around.promoteNeighbour() else { continue }
                    shown = neighbour
                }
                kept.append((p, shown, around))
            }
            guard !kept.isEmpty else { continue }
            keptTabs.append(t)
            tabs.append(kept.map(\.shown.path))
            navigation.append(kept.map { $0.shown.navigation ?? SavedNavigation() })
            active.append(kept.firstIndex { $0.index == activePane(tab: t) ?? 0 } ?? 0)
            // -1 (no such view): that pane opens in the view it would anyway.
            modes.append(kept.map { $0.shown.mode ?? -1 })
            paneTabs.append(kept.map(\.around))
        }
        copy.tabs = tabs
        copy.modes = self.modes == nil ? nil : modes
        copy.navigation = self.navigation == nil ? nil : navigation
        copy.activePanes = activePanes == nil ? nil : active
        copy.selectedTab = selectedTab.flatMap { keptTabs.firstIndex(of: $0) }
        copy.paneTabs = paneTabs.joined().allSatisfy(\.isEmpty) ? nil : paneTabs
        let paths = Set(copy.allPaths)
        let shares = self.shares?.filter { share in paths.contains { $0 == share.key || $0.hasPrefix(share.key + "/") } }
        copy.shares = shares?.isEmpty == false ? shares : nil
        return copy
    }
}

/// A tab around the one on show in a pane: its folder, view and (in the automatic session) history.
package nonisolated struct SavedPaneTab: Codable, Equatable, Sendable {
    package var path: String
    package var mode: Int? = nil
    package var navigation: SavedNavigation? = nil

    package init(path: String, mode: Int? = nil, navigation: SavedNavigation? = nil) {
        self.path = path
        self.mode = mode
        self.navigation = navigation
    }

    private enum CodingKeys: String, CodingKey { case path, mode, navigation }
}

extension SavedPaneTab {
    package nonisolated init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        path = try values.decode(String.self, forKey: .path)
        mode = try? values.decode(Int.self, forKey: .mode)
        navigation = try? values.decode(SavedNavigation.self, forKey: .navigation)
    }
}

/// The tabs of one pane left and right of the one on show, in order.
package nonisolated struct SavedPaneTabs: Codable, Equatable, Sendable {
    package var before: [SavedPaneTab] = []
    package var after: [SavedPaneTab] = []

    package init(before: [SavedPaneTab] = [], after: [SavedPaneTab] = []) {
        self.before = before
        self.after = after
    }

    package var isEmpty: Bool { before.isEmpty && after.isEmpty }

    /// Takes out the tab that shows in place of a gone one: the right neighbour, else the left, as closing a tab does.
    fileprivate mutating func promoteNeighbour() -> SavedPaneTab? {
        if !after.isEmpty { return after.removeFirst() }
        return before.popLast()
    }

    private enum CodingKeys: String, CodingKey { case before, after }

    /// One element of a list, never failing the list: an invalid tab decodes as nil and is left out.
    private struct Element: Decodable {
        let tab: SavedPaneTab?
        nonisolated init(from decoder: Decoder) throws { tab = try? SavedPaneTab(from: decoder) }
    }
}

extension SavedPaneTabs {
    package nonisolated init(from decoder: Decoder) throws {
        self.init()
        guard let values = try? decoder.container(keyedBy: CodingKeys.self) else { return }
        before = ((try? values.decode([Element].self, forKey: .before)) ?? []).compactMap(\.tab)
        after = ((try? values.decode([Element].self, forKey: .after)) ?? []).compactMap(\.tab)
    }
}

extension Workspace {
    package nonisolated init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        name = try values.decode(String.self, forKey: .name)
        tabs = try values.decode([[String]].self, forKey: .tabs)
        modes = try? values.decode([[Int]].self, forKey: .modes)
        saved = try? values.decode(Date.self, forKey: .saved)
        shares = try? values.decode([String: String].self, forKey: .shares)
        navigation = try? values.decode([[SavedNavigation]].self, forKey: .navigation)
        activePanes = try? values.decode([Int].self, forKey: .activePanes)
        selectedTab = try? values.decode(Int.self, forKey: .selectedTab)
        frame = try? values.decode(SavedWindowFrame.self, forKey: .frame)
        paneTabs = (try? values.decode([WindowTabSides].self, forKey: .paneTabs))?.map(\.sides)
    }

    /// One window tab's entry in `paneTabs`: one that can't be read leaves only that window tab without pane tabs.
    private struct WindowTabSides: Decodable {
        let sides: [SavedPaneTabs]
        nonisolated init(from decoder: Decoder) throws { sides = (try? [SavedPaneTabs](from: decoder)) ?? [] }
    }
}

/// A folder a pane is kept for while it can't be shown: its share isn't connected yet, or its disk isn't. The pane shows
/// Home meanwhile, but saves (a workspace update, the session) keep this folder, its view and its share's address.
package nonisolated struct WaitingFolder: Equatable, Sendable {
    package var path: String
    package var mode: Int?
    /// Where its share was mounted and the address that mounts it again; nil for a disk that isn't connected.
    package var mountPoint: String?
    package var address: String?
    /// A saved SFTP server's or bucket's ID, for a folder of its files (connected again, then listed down to it).
    package var server: String? = nil

    package init(path: String, mode: Int? = nil, mountPoint: String? = nil, address: String? = nil, server: String? = nil) {
        self.path = path
        self.mode = mode
        self.mountPoint = mountPoint
        self.address = address
        self.server = server
    }
}

/// How a workspace opens, given what's on disk now: folders that are there, folders on a share to connect to first,
/// folders on a disk that isn't connected, and folders that are gone (their panes are left out, and tabs left with none).
package nonisolated struct WorkspacePlan: Equatable, Sendable {
    package struct Pane: Equatable, Sendable {
        package var path: String
        package var mode: Int?
        /// Set when the folder can't be shown yet: on a share to connect first, or on a disk that isn't connected.
        package var waiting: WaitingFolder?
        package var navigation: SavedNavigation? = nil
        package var active = false
        /// The pane's other tabs, left and right of it, in order.
        package var before: [Pane] = []
        package var after: [Pane] = []
    }

    package var tabs: [[Pane]] = []
    package var selectedTab: Int? = nil
    package var frame: SavedWindowFrame? = nil
    /// Folders known to be gone, in the order they were saved.
    package var missing: [String] = []
    /// Folders on disks that aren't connected (not gone: they're kept).
    package var offline: [String] = []
    /// Shares to connect to before their panes can be shown: mount point → address.
    package var shares: [String: String] = [:]

    /// What would explain `path` being missing: the share it was on (one that's mounted proves the disk under it is
    /// there), else the disk it's on.
    package static func place(explaining path: String, in workspace: Workspace) -> String? {
        explanation(of: path, in: workspace)?.place
    }

    private enum Fate {
        case open, share(mountPoint: String, address: String), offline, missing
    }

    private static func explanation(of path: String, in workspace: Workspace) -> (place: String, away: Fate)? {
        if let share = workspace.share(for: path) {
            return (share.mountPoint, .share(mountPoint: share.mountPoint, address: share.address))
        }
        return DiskOfPath.volume(of: path).map { ($0, .offline) }
    }

    /// Gone only when that's known: it answered it's missing, and so did what would explain it. A share or disk that's
    /// away keeps it waiting for it. Anything not known (a disk that didn't answer in time: a share that stopped, a disk
    /// waking) opens it, and its pane shows what its read finds: nothing is removed or said to be away on no answer.
    private static func fate(of path: String, in workspace: Workspace, answer: (String) -> Bool?) -> Fate {
        guard answer(path) == false else { return .open }
        guard let (place, away) = explanation(of: path, in: workspace) else { return .missing }
        switch answer(place) {
        case false?: return away
        case nil: return .open
        case true?: return .missing
        }
    }

    /// `server` says which saved server a path's files are of (a folder in Strata's copy of its files), if any.
    package init(_ workspace: Workspace, exists: (String) -> Bool, server: (String) -> String? = { _ in nil }) {
        self.init(workspace, answer: { exists($0) }, server: server)
    }

    /// `answer` says whether a path is there, nil when that isn't known (its disk didn't answer in time).
    package init(_ workspace: Workspace, answer: (String) -> Bool?, server: (String) -> String? = { _ in nil }) {
        frame = workspace.frame
        func planned(_ tab: SavedPaneTab) -> Pane? {
            let path = tab.path, mode = tab.mode
            guard !path.isEmpty else { return nil }
            guard SavedDestination.validPath(path) else { missing.append(path); return nil }
            var pane = Pane(path: path, mode: mode, navigation: tab.navigation)
            if let id = server(path) {
                pane.waiting = WaitingFolder(path: path, mode: mode, server: id)
            } else {
                switch Self.fate(of: path, in: workspace, answer: answer) {
                case .open: break
                case .share(let mountPoint, let address):
                    pane.waiting = WaitingFolder(path: path, mode: mode, mountPoint: mountPoint, address: address)
                    shares[mountPoint] = address
                case .offline:
                    pane.waiting = WaitingFolder(path: path, mode: mode)
                    offline.append(path)
                case .missing:
                    missing.append(path)
                    return nil
                }
            }
            return pane
        }
        for (t, tab) in workspace.tabs.enumerated() {
            var panes: [Pane] = []
            for (p, path) in tab.enumerated().prefix(2) {
                let around = workspace.backgroundTabs(tab: t, pane: p) ?? SavedPaneTabs()
                var before = around.before.compactMap(planned)
                let shown = planned(SavedPaneTab(path: path, mode: workspace.mode(tab: t, pane: p),
                                                 navigation: workspace.history(tab: t, pane: p)))
                var after = around.after.compactMap(planned)
                guard var pane = shown ?? (after.isEmpty ? before.popLast() : after.removeFirst()) else { continue }
                pane.active = workspace.activePane(tab: t) == p
                pane.before = before
                pane.after = after
                panes.append(pane)
            }
            if !panes.isEmpty {
                if workspace.selectedTab == t { selectedTab = tabs.count }
                tabs.append(panes)
            }
        }
    }

    /// Where a folder on a share is now that the share is mounted at `mountedAt` (macOS may pick another mount point,
    /// "/Volumes/Share-1", when the old one is taken).
    package static func path(_ path: String, from mountPoint: String, to mountedAt: String) -> String {
        guard path == mountPoint || path.hasPrefix(mountPoint + "/") else { return path }
        let rest = path.dropFirst(mountPoint.count)
        let base = mountedAt.hasSuffix("/") ? String(mountedAt.dropLast()) : mountedAt
        return base + rest
    }
}
