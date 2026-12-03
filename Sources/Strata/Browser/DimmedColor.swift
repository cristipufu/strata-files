import AppKit

extension NSColor {
    /// This color at `alpha`, still following the appearance. `withAlphaComponent` fixes a system color such as the label
    /// color to the appearance in effect when it is called, so a name set while the Mac was light stays black once it
    /// goes dark.
    func following(alpha: CGFloat) -> NSColor {
        NSColor(name: nil) { appearance in
            var dimmed = self
            appearance.performAsCurrentDrawingAppearance { dimmed = self.withAlphaComponent(alpha) }
            return dimmed
        }
    }
}
