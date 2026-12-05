import AppKit
import Testing
@testable import Strata

/// The files of `host` never occupy the toolbar's area of `root`: the host's own view, or the side of the window that
/// holds it under a tab strip.
func expectFilesBelowToolbar(_ host: PaneHostViewController, in root: NSView? = nil) throws {
    let root = root ?? host.view
    let safe = root.safeAreaRect
    let files = host.browser.view.convert(host.browser.view.bounds, to: root)
    let height = root.isFlipped ? safe.minY - root.bounds.minY : root.bounds.maxY - safe.maxY
    try #require(height > 0, "The fixture must reserve a real toolbar area.")
    let toolbar = NSRect(x: root.bounds.minX, y: root.isFlipped ? root.bounds.minY : safe.maxY,
                         width: root.bounds.width, height: height)
    let overlaps = files.intersects(toolbar)
    #expect(!overlaps, "Scrolled filenames must never occupy the toolbar, including gaps between its controls.")
    #expect(host.browser.view.clipsToBounds, "Nested scroll views must not draw outside the file viewport.")
}
