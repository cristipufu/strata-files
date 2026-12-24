import Foundation

struct SidebarSectionLayout {
    let defaults: [SidebarSection]
    let visible: [SidebarSection]
    let hiddenSections: [SidebarSection]
    let hiddenRows: [SidebarItem]
    private let order: [String]

    init(_ sections: [SidebarSection], saved: [String], hiddenSectionIDs: Set<String> = [], hiddenItemKeys: Set<String> = []) {
        defaults = sections
        let byID = Dictionary(sections.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let enabledIDs = sections.filter(\.isEnabled).map(\.id)
        // Keep a saved position while a section is disabled. A never-enabled section has no position to save yet.
        var preferred = enabledIDs.contains(SidebarSection.devicesID)
            ? Self.placing(unsaved: SidebarSection.devicesID, before: SidebarSection.locationsID, in: saved) : saved
        preferred = Self.placing(unsaved: SidebarSection.networkID, after: SidebarSection.serversID, in: preferred)
        var seen = Set<String>()
        order = (preferred + enabledIDs).filter { byID[$0] != nil && seen.insert($0).inserted }
        let ordered = order.compactMap { byID[$0] }.filter(\.isEnabled)
        hiddenSections = ordered.filter { hiddenSectionIDs.contains($0.id) }
        // Restore a section first. Its individually hidden rows stay hidden until explicitly shown.
        var rowsToRestore: [SidebarItem] = []
        var offeredKeys = Set<String>()
        visible = ordered.filter { !hiddenSectionIDs.contains($0.id) }.compactMap { section in
            let shown = section.items.filter { item in
                guard let key = item.hideKey, hiddenItemKeys.contains(key) else { return true }
                if offeredKeys.insert(key).inserted { rowsToRestore.append(item) }
                return false
            }
            guard !shown.isEmpty else { return nil }
            return shown.count == section.items.count ? section : SidebarSection(id: section.id, title: section.title, items: shown)
        }
        hiddenRows = rowsToRestore
    }

    /// A section you've never moved belongs next to the one it goes with, not at the end of your order.
    private static func placing(unsaved id: String, before neighbor: String, in saved: [String]) -> [String] {
        guard !saved.contains(id), let index = saved.firstIndex(of: neighbor) else { return saved }
        var order = saved
        order.insert(id, at: index)
        return order
    }

    private static func placing(unsaved id: String, after neighbor: String, in saved: [String]) -> [String] {
        Array(placing(unsaved: id, before: neighbor, in: saved.reversed()).reversed())
    }

    /// AppKit numbers gaps before removing the dragged row. Anchor the move to the visible neighbor
    /// it crosses, so sections that temporarily have no items keep their place among the others.
    func moving(_ id: String, toGap gap: Int) -> [String]? {
        guard let source = visible.firstIndex(where: { $0.id == id }), (0...visible.count).contains(gap),
              gap != source, gap != source + 1 else { return nil }
        let movingDown = gap > source
        let neighbor = visible[movingDown ? gap - 1 : gap].id
        var result = order.filter { $0 != id }
        guard let neighborIndex = result.firstIndex(of: neighbor) else { return nil }
        result.insert(id, at: movingDown ? neighborIndex + 1 : neighborIndex)
        return result
    }
}
