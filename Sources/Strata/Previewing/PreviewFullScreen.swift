import Foundation

/// AppKit animates full-screen changes. Coalesce requests until its delegate confirms the preceding transition.
struct PreviewFullScreen {
    private var requested: Bool?
    private var changing = false

    mutating func request(_ target: Bool, current: Bool) -> Bool {
        requested = target
        return needsToggle(current: current)
    }

    mutating func willChange() { changing = true }

    mutating func didChange(to current: Bool) -> Bool {
        changing = false
        return needsToggle(current: current)
    }

    private mutating func needsToggle(current: Bool) -> Bool {
        guard !changing, let requested else { return false }
        guard requested != current else { self.requested = nil; return false }
        changing = true
        return true
    }
}
