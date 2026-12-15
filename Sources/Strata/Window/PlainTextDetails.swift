import AppKit

/// Scrollable, selectable text for file paths or external output. Never interpret links or rich text.
enum PlainTextDetails {
    static func scrollView(_ value: String) -> NSScrollView {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 440, height: 170))
        scroll.hasVerticalScroller = true
        let text = NSTextView(frame: NSRect(origin: .zero, size: scroll.contentSize))
        text.isEditable = false
        text.isRichText = false
        text.isSelectable = true
        text.isAutomaticLinkDetectionEnabled = false
        text.isVerticallyResizable = true
        text.isHorizontallyResizable = false
        text.autoresizingMask = [.width]
        text.textContainer?.widthTracksTextView = true
        text.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        text.string = value
        scroll.documentView = text
        return scroll
    }
}
