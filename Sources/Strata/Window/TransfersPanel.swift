import AppKit

/// The browser supplies its queue and reveal action and releases the panel when its window closes.
final class TransfersPanel: NSWindowController, NSWindowDelegate {
    private var closed: (() -> Void)?

    init(queue: TransferQueue, reveal: @escaping (any QueueJob) -> Void, closed: @escaping () -> Void) {
        self.closed = closed
        let size = NSSize(width: 580, height: 380)
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                            styleMask: [.titled, .closable, .resizable, .utilityWindow], backing: .buffered, defer: true)
        let controller = TransfersViewController(queue: queue, presentation: .window)
        controller.onReveal = reveal
        panel.title = TransfersToolbarItem.localizedLabel
        panel.isReleasedWhenClosed = false
        panel.contentViewController = controller
        panel.contentMinSize = NSSize(width: 360, height: 140)
        panel.setContentSize(size)
        super.init(window: panel)
        panel.delegate = self
        panel.center()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func windowWillClose(_ notification: Notification) {
        let completion = closed
        closed = nil
        window?.contentViewController = nil
        completion?()
    }
}

/// A container destination can require reading its local copy metadata. Resolve queued rows one at a time.
actor TransferDestinations {
    private let copies: CopyProviders
    init(copies: CopyProviders) { self.copies = copies }
    func path(for url: URL) -> String {
        guard !Task.isCancelled else { return "" }
        return copies.displayPath(url) ?? url.path
    }
}
