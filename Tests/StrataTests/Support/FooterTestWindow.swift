import AppKit
@testable import Strata

/// Drives AppKit footer visibility without ordering a test window onto the user's screen.
final class FooterTestWindow: NSWindow {
    var unobscured = true
    override var isVisible: Bool { true }
    override var occlusionState: NSWindow.OcclusionState { unobscured ? [.visible] : [] }

    convenience init(browser: BrowserViewController) { self.init(hosting: browser) }

    init(hosting controller: NSViewController) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 800, height: 500), styleMask: .borderless, backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        contentViewController = controller
    }
}
