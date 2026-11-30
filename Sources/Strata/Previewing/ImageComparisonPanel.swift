import AppKit
import StrataPreviews

/// One browser window owns the pair, its native panel and both outstanding reads.
@MainActor final class ImageComparisonPanel: NSObject, NSWindowDelegate {
    struct Pair: Equatable {
        let left: URL
        let right: URL
        let leftRevision: Int
        let rightRevision: Int

        init?(panes: [Pane]) {
            guard panes.count == 2, let left = Self.image(in: panes[0]), let right = Self.image(in: panes[1]) else { return nil }
            self.left = left
            self.right = right
            leftRevision = panes[0].browser.navigationRevision
            rightRevision = panes[1].browser.navigationRevision
        }

        private static func image(in pane: Pane) -> URL? {
            let entries = pane.browser.selectedEntries
            guard entries.count == 1, let entry = entries.first, entry.isRegular, !entry.isSymlink,
                  LiveTextImagePreview.supports(entry.contentType) else { return nil }
            return entry.url
        }
    }

    private(set) var pair: Pair?
    private(set) var panel: NSPanel?
    private(set) var comparison: ImageComparisonView?

    isolated deinit { close() }

    func show(_ pair: Pair, from source: NSView, services: BrowserServices) {
        close()
        let copies = services.copies
        let comparison = ImageComparisonView(left: pair.left, right: pair.right) { url in
            guard copies.isPlaceholder(url) else { return }
            try await copies.fetch([url])
            try Task.checkCancellation()
            guard !copies.isPlaceholder(url) else { throw CocoaError(.fileReadNoSuchFile) }
        }
        let panel = ComparisonPanel(contentRect: NSRect(x: 0, y: 0, width: 1040, height: 640),
                                    styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = true
        panel.title = StrataCommand.compareImages.title
        panel.contentViewController = ImageComparisonController(comparison, clipboard: services.clipboard)
        BrowserWindows.positionPreview(panel, from: source, requested: services.preferences.previewWindowSize)
        ThemeStyle.bind(panel)
        panel.delegate = self
        self.comparison = comparison
        self.pair = pair
        self.panel = panel
        if !services.windows.preview(panel, source), self.panel === panel { close() }
    }

    func close() {
        let window = panel
        clear()
        window?.close()
    }

    func windowWillClose(_ notification: Notification) {
        if let panel, notification.object as? NSWindow === panel { clear() }
    }

    private func clear() {
        panel?.delegate = nil
        panel = nil
        pair = nil
        comparison?.stop()
        comparison = nil
    }
}

/// Keep keyboard zoom and text copy in the comparison. File commands terminate here in the responder chain.
final class ImageComparisonController: ReadOnlyPreviewController, NSMenuItemValidation {
    private let comparison: ImageComparisonView
    private let clipboard: Clipboard

    init(_ comparison: ImageComparisonView, clipboard: Clipboard) {
        self.comparison = comparison
        self.clipboard = clipboard
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { return nil }

    override func loadView() { view = comparison }

    @objc func biggerIcons(_ sender: Any?) { comparison.zoom(larger: true) }
    @objc func smallerIcons(_ sender: Any?) { comparison.zoom(larger: false) }
    @objc func copy(_ sender: Any?) { if let text = comparison.selectedText { clipboard.copyText(text) } }
    @objc func toggleQuickLook(_ sender: Any?) { view.window?.performClose(sender) }
    @objc func undo(_ sender: Any?) {}
    @objc func redo(_ sender: Any?) {}
    @objc func openSelection(_ sender: Any?) {}
    @objc func copyPath(_ sender: Any?) {}

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(biggerIcons(_:)), #selector(smallerIcons(_:)): comparison.canZoom
        case #selector(copy(_:)): comparison.selectedText != nil
        case #selector(toggleQuickLook(_:)): true
        default: false
        }
    }
}

private final class ComparisonPanel: NSPanel {
    override var canBecomeMain: Bool { true }
    override func cancelOperation(_ sender: Any?) { performClose(nil) }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == KeyCode.space, event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty {
            if !event.isARepeat { performClose(nil) }
        } else { super.keyDown(with: event) }
    }
}
