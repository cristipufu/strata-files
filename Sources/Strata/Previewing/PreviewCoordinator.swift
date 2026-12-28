import AppKit
import StrataModel
import Quartz

/// One preview per service environment, with a weak originating pane. Selection changes explicitly replace its root.
@MainActor final class PreviewCoordinator: NSObject, NSWindowDelegate {
    private let preferences: Prefs
    private let directories: DirectoryReader
    private let copies: CopyProviders
    private let thumbnails: FileThumbnails
    private let clipboard: Clipboard
    private let media: MediaAnalysisReader
    private let openFile: (URL) -> Void
    private let presentPanel: (NSPanel, NSView) -> Bool
    private weak var owner: BrowserViewController?
    private var ownerID: ObjectIdentifier?
    private var ownerRevision = 0
    private var fullScreen = PreviewFullScreen()
    private let passwordPrompt = ArchivePasswordPrompt()
    private(set) var panel: NSPanel?
    private(set) var content: PreviewBrowserController?

    var isOpen: Bool { content != nil }

    init(preferences: Prefs, directories: DirectoryReader, copies: CopyProviders, thumbnails: FileThumbnails,
         clipboard: Clipboard, media: MediaAnalysisReader = MediaAnalysisReader(), openFile: @escaping (URL) -> Void, presentPanel: @escaping (NSPanel, NSView) -> Bool) {
        self.preferences = preferences
        self.directories = directories
        self.copies = copies
        self.thumbnails = thumbnails
        self.clipboard = clipboard
        self.media = media
        self.openFile = openFile
        self.presentPanel = presentPanel
        super.init()
    }

    isolated deinit { close() }

    func show(_ entry: FileEntry, from browser: BrowserViewController, present: Bool = true) {
        show([entry], from: browser, present: present)
    }

    func show(_ entries: [FileEntry], from browser: BrowserViewController, present: Bool = true) {
        guard !entries.isEmpty else { return close() }
        if content == nil {
            let session = PreviewSession(reader: directories, isPlaceholder: { [copies] in copies.isPlaceholder($0) })
            session.archiveAccess.requestPassword = { [weak self] challenge in
                guard let prompt = self?.passwordPrompt else { return nil }
                return await prompt.request(challenge, in: self?.panel, confirmation: String(localized: "Open"))
            }
            session.archiveAccess.cancelPassword = { [weak self] in self?.passwordPrompt.cancel() }
            let content = PreviewBrowserController(session: session, preferences: preferences, thumbnails: thumbnails, copies: copies, clipboard: clipboard, media: media)
            let panel = PreviewPanel(contentRect: NSRect(origin: .zero, size: PreviewLayout.defaultSize),
                                     styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            panel.collectionBehavior = [.fullScreenPrimary]
            panel.isReleasedWhenClosed = false
            panel.hidesOnDeactivate = true
            panel.contentViewController = content
            BrowserWindows.positionPreview(panel, from: browser.viewIfLoaded, requested: preferences.previewWindowSize)
            panel.systemItem = content.systemItem
            panel.delegate = self
            panel.onClose = { [weak self] in self?.dismiss() }
            panel.onSpace = { [weak self] in self?.spacePressed() }
            panel.documentHandlesSpace = { [weak content, weak panel] in
                guard let content, content.sequence.hasMultipleItems, let responder = panel?.firstResponder as? NSView else { return false }
                return responder.isDescendant(of: content.fileView)
            }
            panel.onIndex = { [weak content] in
                guard let content, content.editor == nil, content.sequence.hasMultipleItems else { return false }
                content.sequence.toggleIndex()
                return true
            }
            content.sequence.onItem = { [weak self] in self?.display($0) }
            content.sequence.onFullScreen = { [weak self] in self?.requestFullScreen($0) }
            panel.onNavigate = { [weak self] event in self?.handleNavigationKey(event) ?? false }
            panel.onTab = { [weak self] in self?.focusContainerBrowser() ?? false }
            content.outline.onClose = { [weak self] in self?.close() }
            content.comparisonForEntry = { [weak self] entry in
                guard let browser = self?.owner, let window = browser.viewIfLoaded?.window?.windowController as? BrowserWindowController else { return nil }
                return window.comparisonPair(for: entry, in: browser)
            }
            content.onAction = { [weak self] action, target in self?.perform(action, target: target) }
            ThemeStyle.bind(panel)
            self.content = content
            self.panel = panel
        }
        owner = browser
        ownerID = ObjectIdentifier(browser)
        ownerRevision = browser.navigationRevision
        content?.sequence.replace(with: entries, preservingCurrent: false)
        if present, let panel, let session = content?.session {
            let generation = session.generation
            if !presentPanel(panel, browser.focusView), self.panel === panel, session.generation == generation { close() }
        }
    }

    private func display(_ entry: FileEntry) {
        guard let browser = owner, browser.navigationRevision == ownerRevision else { return close() }
        content?.systemItem.dismiss()
        content?.session.show(entry, showHidden: preferences.showHidden, applications: browser.applicationFolders)
        panel?.makeFirstResponder(nil)
    }

    private func spacePressed() {
        if content?.editor != nil { return }
        if let sequence = content?.sequence, sequence.inSlideshow { sequence.togglePlayback() }
        else { dismiss() }
    }

    private func dismiss() {
        if content?.editor != nil { content?.endEditing(); return }
        if let sequence = content?.sequence, sequence.showsIndex { sequence.toggleIndex() }
        else if let sequence = content?.sequence, sequence.inSlideshow { sequence.endSlideshow() }
        else { close() }
    }

    private func requestFullScreen(_ requested: Bool) {
        guard let panel, fullScreen.request(requested, current: panel.styleMask.contains(.fullScreen)) else { return }
        owner?.services.windows.togglePreviewFullScreen(panel)
    }

    func windowWillEnterFullScreen(_ notification: Notification) {
        if notification.object as? NSWindow === panel { fullScreen.willChange() }
    }

    func windowWillExitFullScreen(_ notification: Notification) {
        if notification.object as? NSWindow === panel { fullScreen.willChange() }
    }

    func windowDidEnterFullScreen(_ notification: Notification) { finishFullScreenTransition(notification, entered: true) }
    func windowDidExitFullScreen(_ notification: Notification) { finishFullScreenTransition(notification, entered: false) }

    private func finishFullScreenTransition(_ notification: Notification, entered: Bool) {
        guard let panel, notification.object as? NSWindow === panel else { return }
        if fullScreen.didChange(to: entered) { owner?.services.windows.togglePreviewFullScreen(panel) }
        else if !entered { content?.sequence.endSlideshow() }
    }

    func windowDidFailToEnterFullScreen(_ window: NSWindow) {
        guard window === panel else { return }
        fullScreen = PreviewFullScreen()
        content?.sequence.endSlideshow()
    }

    func windowDidFailToExitFullScreen(_ window: NSWindow) {
        if window === panel { fullScreen = PreviewFullScreen() }
    }

    func handleNavigationKey(_ event: NSEvent) -> Bool {
        guard isOpen, let browser = owner, browser.navigationRevision == ownerRevision,
              let panel, let content, content.editor == nil, panel.attachedSheet == nil,
              (panel.firstResponder as? NSText)?.isEditable != true,
              ((panel.firstResponder as? NSTextView)?.selectedRange().length ?? 0) == 0,
              !content.fileView.hasSelectedImageText else { return false }
        if content.session.isContainer {
            if panel.firstResponder === content.focusView || content.session.selected != nil {
                return false
            }
        }
        if let table = panel.firstResponder as? NSTableView, !table.selectedRowIndexes.isEmpty {
            return false
        }
        if content.sequence.hasMultipleItems {
            guard !content.sequence.showsIndex, event.type == .keyDown,
                  event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
                  (panel.firstResponder as? NSView)?.isDescendant(of: content.fileView) != true else { return false }
            switch event.specialKey {
            case .leftArrow: content.sequence.choose(content.sequence.position - 1)
            case .rightArrow: content.sequence.choose(content.sequence.position + 1)
            default: return false
            }
            return true
        }
        return browser.handlePreviewKey(event, in: panel)
    }

    func focusContainerBrowser() -> Bool {
        guard isOpen, let panel, let content, content.editor == nil, content.session.isContainer,
              (panel.firstResponder as? NSText)?.isEditable != true,
              panel.firstResponder !== content.focusView else { return false }
        panel.makeFirstResponder(content.focusView)
        if content.session.selected == nil {
            if content.mode == .list, content.outline.numberOfRows > 0 {
                content.outline.selectRowIndexes([0], byExtendingSelection: false)
            } else if let first = content.listing.roots.first {
                content.session.select(first)
            }
        }
        return true
    }

    func selectionChanged(in browser: BrowserViewController) {
        guard isOpen else { return }
        guard owner === browser else {
            if let window = browser.viewIfLoaded?.window, window === owner?.viewIfLoaded?.window { content?.refreshImageComparison() }
            return
        }
        let selected = browser.selectedEntries
        guard ownerRevision == browser.navigationRevision, !selected.isEmpty, let content else { return close() }
        guard !content.sequence.hasSelection(selected) else { content.refreshImageComparison(); return }
        content.sequence.replace(with: selected, preservingCurrent: true)
    }

    func perform(_ action: PreviewAction, target: PreviewCommandTarget) {
        guard let browser = owner, browser.navigationRevision == ownerRevision,
              let content, content.canPerform(action, target: target), target.matches(content.session) else { return }
        switch action {
        case .copy where target.entry.map({ copies.contains($0.url) }) == true,
             .systemQuickLook where target.entry.map({ copies.contains($0.url) }) == true,
             .open where target.entry.map({ copies.contains($0.url) && !$0.isFolder }) == true:
            performProvider(action, target: target, browser: browser, content: content)
        case .copy where target.entry == nil:
            let clipboardChange = clipboard.pasteboard.changeCount
            content.copyArchiveMember(target) { [weak self, weak content, weak browser] lease in
                guard let self, let content, let browser, owner === browser,
                      browser.navigationRevision == ownerRevision, self.content === content,
                      target.matches(content.session), clipboard.pasteboard.changeCount == clipboardChange else { return }
                lease.keepForClipboard()
                clipboard.write([lease.url], cut: false)
            }
        case .open where target.entry == nil, .systemQuickLook where target.entry == nil:
            content.openArchiveMember(target) { [weak self, weak content, weak browser] lease in
                guard let self, let content, let browser, owner === browser,
                      browser.navigationRevision == ownerRevision, self.content === content,
                      target.matches(content.session) else { return }
                if action == .systemQuickLook {
                    content.systemItem.show(lease.url, retaining: lease, from: content.view, windows: browser.services.windows)
                } else {
                    lease.keepForClipboard()
                    openFile(lease.url)
                }
            }
        case .copy:
            guard let entry = target.entry else { return }
            clipboard.write([entry.url], cut: false)
        case .copyPath:
            guard let path = target.path(copies: copies) else { return }
            clipboard.copyText(path)
        case .open:
            guard let entry = target.entry else { return }
            if entry.isFolder {
                close()
                browser.delegate?.browser(browser, navigateTo: entry.url)
            } else {
                openFile(entry.url)
            }
        case .markup, .rotateLeft, .rotateRight:
            if content.sequence.inSlideshow { content.sequence.endSlideshow() }
            let suggested = target.entry.flatMap { copies.contains($0.url) ? nil : $0.url.deletingLastPathComponent() }
            let output = PreviewEditSave(files: browser.services.files, windows: browser.services.windows, undo: browser.undoManager,
                                         suggestedFolder: suggested) { [weak self, weak content, weak browser] in
                guard let self, let browser, let content, owner === browser, self.content === content,
                      browser.navigationRevision == ownerRevision else { return false }
                return target.matches(content.session)
            }
            content.edit(target, saving: output, turn: action == .markup ? 0 : (action == .rotateRight ? 1 : -1))
        case .compareImages:
            guard let pair = target.imagePair, let entry = target.entry,
                  let window = browser.viewIfLoaded?.window?.windowController as? BrowserWindowController,
                  window.comparisonPair(for: entry, in: browser) == pair else { return }
            window.compareImages(nil)
        case .systemQuickLook:
            guard let entry = target.entry else { return }
            content.systemItem.show(entry.url, retaining: nil, from: content.view, windows: browser.services.windows)
        case .showInStrata:
            guard let entry = target.entry else { return }
            close()
            browser.delegate?.browser(browser, reveal: entry.url)
        }
    }

    private func performProvider(_ action: PreviewAction, target: PreviewCommandTarget, browser: BrowserViewController,
                                 content: PreviewBrowserController) {
        let clipboardChange = clipboard.pasteboard.changeCount
        content.providerContent.perform(action, target: target, session: content.session) { [weak self, weak content, weak browser] entry, lease in
            guard let self, let content, let browser, owner === browser, self.content === content,
                  browser.navigationRevision == ownerRevision, target.isActive(in: content.session) else { return }
            if action == .copy {
                guard clipboard.pasteboard.changeCount == clipboardChange, let lease else { return }
                lease.keepForClipboard()
                clipboard.write([lease.url], cut: false)
            } else if action == .systemQuickLook {
                guard let lease else { return }
                content.systemItem.show(lease.url, retaining: lease, from: content.view, windows: browser.services.windows)
            } else { openFile(entry.url) }
            if target.isActive(in: content.session) { content.session.fetched(entry) }
        }
    }

    func invalidate(owner browser: BrowserViewController) {
        guard ownerID == ObjectIdentifier(browser) else { return }
        close()
    }

    func close() {
        let browser = owner
        owner = nil
        ownerID = nil
        fullScreen = PreviewFullScreen()
        content?.close()
        content = nil
        let window = panel
        panel = nil
        window?.delegate = nil
        window?.close()
        if let window = browser?.viewIfLoaded?.window, window.isKeyWindow { browser?.focus(in: window) }
    }

    func windowWillClose(_ notification: Notification) {
        guard notification.object as? NSWindow === panel else { return }
        panel?.delegate = nil
        panel = nil
        close()
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        guard let panel, notification.object as? NSWindow === panel else { return }
        preferences.previewWindowSize = panel.contentRect(forFrameRect: panel.frame).size
    }
}

@MainActor private final class PreviewPanel: NSPanel {
    weak var systemItem: SystemPreviewItem?

    nonisolated override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool {
        MainActor.assumeIsolated { systemItem?.url != nil }
    }

    nonisolated override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated { if let panel { systemItem?.begin(panel) } }
    }

    nonisolated override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated { if let panel { systemItem?.end(panel) } }
    }

    var onClose: (() -> Void)?
    var onNavigate: ((NSEvent) -> Bool)?
    var onTab: (() -> Bool)?
    var onSpace: (() -> Void)?
    var documentHandlesSpace: (() -> Bool)?
    var onIndex: (() -> Bool)?

    override func cancelOperation(_ sender: Any?) { onClose?() }

    private var focusedControlHandlesSpace: Bool {
        firstResponder is NSButton || firstResponder is NSSegmentedControl || (firstResponder as? NSTextView)?.isEditable == true
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if attachedSheet == nil, (firstResponder as? NSText)?.isEditable != true,
           let content = contentViewController as? PreviewBrowserController, !content.sequence.showsIndex {
            let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
            let key = event.charactersIgnoringModifiers?.lowercased()
            if modifiers == .command, key == "l" || key == "r" {
                let action: PreviewAction = key == "r" ? .rotateRight : .rotateLeft
                if let editor = content.editor { editor.rotate(clockwise: action == .rotateRight); return true }
                if let target = content.commandTarget, content.canPerform(action, target: target) {
                    content.perform(action)
                    return true
                }
            }
            if let editor = content.editor, modifiers == .command, key == "d" { editor.duplicateItem(); return true }
        }
        return super.performKeyEquivalent(with: event)
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, attachedSheet == nil, (firstResponder as? NSText)?.isEditable != true,
           event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command,
           [KeyCode.returnKey, KeyCode.numpadEnter].contains(event.keyCode), onIndex?() == true { return }
        if event.type == .keyDown, attachedSheet == nil,
           event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty {
            if event.charactersIgnoringModifiers == " ", !focusedControlHandlesSpace, documentHandlesSpace?() != true {
                if !event.isARepeat { onSpace?() }
                return
            }
            if event.keyCode == 48, onTab?() == true {
                return
            }
            if let key = event.specialKey,
               [.leftArrow, .rightArrow, .downArrow, .upArrow].contains(key),
               onNavigate?(event) == true {
                return
            }
        }
        super.sendEvent(event)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { onClose?() } else { super.keyDown(with: event) }
    }
}
