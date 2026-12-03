import AppKit
@testable import Strata

/// Drives the sidebar's visibility without ordering a test window onto the user's screen.
final class SidebarTestWindow: NSWindow {
    var unobscured = true
    override var isVisible: Bool { true }
    override var occlusionState: NSWindow.OcclusionState { unobscured ? [.visible] : [] }

    init(sidebar: SidebarViewController) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 260, height: 600), styleMask: .borderless, backing: .buffered, defer: false)
        contentViewController = sidebar
    }
}
