import AppKit

/// Local commands receive their file owner separately, so the shared pane surface carries only presentation and work.
@MainActor protocol PaneCommandContext: AnyObject {
    /// Where the pane's own decisions ask: nil while it is a tab in the background.
    var commandWindow: NSWindow? { get }
    var transferWindow: NSWindow? { get }
    var isOnShow: () -> Bool { get }
    var visibilityRevision: Int { get }
    var navigationRevision: Int { get }
    var selectionRevision: Int { get }
    var selectedURLs: [URL] { get }
    var presentAlert: BrowserWindows.Alert { get }
    var targetDirectory: URL? { get }
    var commandWork: Task<Void, Never>? { get set }
    /// Selects `urls` once the folder shows them, listing it again now.
    func selectWhenShown(_ urls: [URL])
    func renameWhenShown(_ url: URL, in directory: URL)
    func refresh()
}

extension PaneCommandContext {
    /// A pane can return to the same folder and selection after its tab was hidden.
    func currentPresentation() -> () -> Bool {
        let visibility = visibilityRevision, navigation = navigationRevision
        guard isOnShow() else { return { false } }
        return { [weak self] in
            guard let self else { return false }
            return isOnShow() && visibilityRevision == visibility && navigationRevision == navigation
        }
    }

    func currentSelectionDecision() -> PaneSelectionDecision { PaneSelectionDecision(self) }
}

/// The selection that requested a destructive action. A refresh may remove items already moved to Trash.
@MainActor struct PaneSelectionDecision {
    private weak var context: (any PaneCommandContext)?
    private let presentation: () -> Bool
    private let revision: Int
    private let urls: [URL]

    fileprivate init(_ context: any PaneCommandContext) {
        self.context = context
        presentation = context.currentPresentation()
        revision = context.selectionRevision
        urls = context.selectedURLs
    }

    func isCurrent() -> Bool { matches(remaining: nil) }

    func matches(remaining: Set<URL>?) -> Bool {
        guard presentation(), let context, context.selectionRevision == revision else { return false }
        let selected = context.selectedURLs
        if selected == urls { return true }
        guard let remaining, !selected.isEmpty else { return false }
        return selected == urls.filter(remaining.contains)
    }
}

@MainActor protocol BrowserCommandContext: PaneCommandContext {
    var services: BrowserServices { get }
    var preferences: Prefs { get }
    func footerDidChange()
    func refreshServerFolder()
    /// Copies or moves `urls` into `target` through the pane's queue (onto a server, its server commands).
    func transfer(_ urls: [URL], into target: URL, move: Bool)
}
