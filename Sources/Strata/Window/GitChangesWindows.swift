import AppKit

/// Review windows belong to the same environment as their Git store, independently of any browser's lifetime.
final class GitChangesWindows: NSObject {
    private struct Scope: Hashable {
        let root: URL
        let folder: String
        let filter: GitChangesFilter
    }

    private let store: GitStatusStore
    private let clipboard: Clipboard
    private let preferences: Prefs
    private let present: (NSWindow) -> Void
    private var windows: [Scope: GitChangesWindow] = [:]
    var count: Int { windows.count }

    init(store: GitStatusStore, clipboard: Clipboard, preferences: Prefs, present: @escaping (NSWindow) -> Void) {
        self.store = store
        self.clipboard = clipboard
        self.preferences = preferences
        self.present = present
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(integrationChanged), name: .gitIntegrationDidChange, object: store)
    }

    isolated deinit { closeAll() }

    @discardableResult func open(_ snapshot: GitStatusSnapshot, folder: String, filter: GitChangesFilter,
                                 initial: GitPathStatus? = nil) -> NSWindow? {
        guard store.isEnabled else { return nil }
        let scope = Scope(root: snapshot.root, folder: folder, filter: filter)
        let controller = windows[scope] ?? GitChangesWindow()
        windows[scope] = controller
        controller.onClose = { [weak self] in self?.windows.removeValue(forKey: scope) }
        let content = GitChangesController(snapshot: snapshot, folder: folder, filter: filter, initial: initial,
                                          clipboard: clipboard, preferences: preferences)
        controller.review(content, repository: snapshot.root.lastPathComponent)
        if let window = controller.window { present(window) }
        return controller.window
    }

    @objc private func integrationChanged() { if !store.isEnabled { closeAll() } }

    private func closeAll() {
        let active = Array(windows.values)
        windows.removeAll()
        for controller in active { controller.close() }
    }
}

private final class GitChangesWindow: NSWindowController, NSWindowDelegate {
    var onClose: (() -> Void)?

    init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 920, height: 520),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.contentMinSize = NSSize(width: 720, height: 320)
        window.collectionBehavior = [.fullScreenPrimary]
        window.tabbingMode = .disallowed
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        ThemeStyle.apply(to: window)
        window.center()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    func review(_ content: GitChangesController, repository: String) {
        guard let window else { return }
        (window.contentViewController as? GitChangesController)?.stop()
        let frame = window.frame
        window.title = String(localized: "Git Changes") + " — " + GitDiffText.visible(repository)
        window.contentViewController = content
        if window.frame != frame, !window.styleMask.contains(.fullScreen) { window.setFrame(frame, display: false) }
    }

    override func close() {
        endReview()
        super.close()
    }

    func windowWillClose(_ notification: Notification) { endReview() }

    private func endReview() {
        (window?.contentViewController as? GitChangesController)?.stop()
        window?.contentViewController = nil
        let completion = onClose
        onClose = nil
        completion?()
    }
}
