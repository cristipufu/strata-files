import AppKit

extension NSPasteboard.PasteboardType {
    static let paneTab = Self("dev.strata.pane-tab")
}

nonisolated enum PaneTabDrop {
    enum Decision: Equatable { case reorder(to: Int), move(to: Int), refuse }

    /// `source` is where the dragged tab is now (nil: it no longer belongs to this window). `position` is the gap
    /// between the target side's tabs the drop landed in.
    static func decision(source: (side: Int, index: Int, count: Int)?, targetSide: Int, position: Int, targetCount: Int) -> Decision {
        guard let source else { return .refuse }
        if source.side == targetSide {
            let gap = PaneTabOrder.clamped(position, count: source.count)
            return .reorder(to: gap > source.index ? gap - 1 : gap)
        }
        guard source.count > 1 else { return .refuse }
        return .move(to: PaneTabOrder.clamped(position, count: targetCount))
    }
}
