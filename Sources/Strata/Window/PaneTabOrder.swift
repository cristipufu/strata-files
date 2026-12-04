nonisolated enum PaneTabOrder {
    /// Where a new tab goes: right after the one on show.
    static func insertion(afterShown shown: Int) -> Int {
        shown + 1
    }

    /// The index on show once the tab at `closed` is gone (an index into the list without it); nil for a side's only tab or an index out of range.
    static func shownAfterClosing(_ closed: Int, shown: Int, count: Int) -> Int? {
        guard count > 1, (0..<count).contains(closed) else { return nil }
        if closed == shown { return min(closed, count - 2) }
        return closed < shown ? shown - 1 : shown
    }

    /// The index of the tab on show after moving `from` to `to` (`to` is an index into the list without the moved tab); nil when out of range.
    static func shownAfterMoving(from: Int, to: Int, shown: Int, count: Int) -> Int? {
        guard (0..<count).contains(from), (0..<count).contains(to) else { return nil }
        if shown == from { return to }
        let withoutMoved = shown > from ? shown - 1 : shown
        return withoutMoved >= to ? withoutMoved + 1 : withoutMoved
    }

    /// A drop position limited to 0...count.
    static func clamped(_ position: Int, count: Int) -> Int {
        min(max(position, 0), count)
    }
}
