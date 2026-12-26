import AppKit

/// What a pane shows. Searches and Recents are places in the history like folders.
enum Destination: Equatable {
    case folder(URL)
    case search(String, scope: URL?)
    case recents
    case duplicates
}

/// One side of a window: a browser with its own place and back/forward history.
final class Pane {
    let browser: BrowserViewController
    /// Changed by going somewhere (`navigate(to:)`), or by the place's read finding it to be another folder
    /// (`settle(at:)`, where a link led): the same visit, not a new one.
    private(set) var destination: Destination
    private(set) var navigationRevision = 0
    /// Going to a folder counts as a visit to it once it has been listed (where a link led, if it was one).
    var countsVisitOnLanding = false
    let opening: FolderOpenSession
    let notices = PaneNotices()
    private(set) var scopeBar: SearchScopeBar?
    /// The current folder, or the last one shown before a search or Recents.
    var location: URL
    var displayedFolder: URL? {
        guard case .folder = destination, waiting == nil else { return nil }
        // Columns may still have the previous folder's rows during the first read.
        return browser.isLoadingFolder ? browser.directory : browser.displayedDirectory
    }
    var history = PaneHistory()
    /// The drag whose spring-loading last moved this pane: the rest of that dive adds no Back steps.
    var springDrag: Int?
    /// The folder on show, for the Inspector when nothing's selected; read away from the main thread.
    private(set) var folderEntry: FileEntry?
    private(set) var folderEntryRead: Task<Void, Never>?
    /// In column view, the folder of the focused column (deeper than `location`).
    var columnLocation: URL?
    lazy var search = PaneSearch(pane: self, services: browser.services)
    /// A workspace folder this pane is kept for until its share or disk is connected (it shows Home meanwhile).
    /// Going anywhere else lets it go.
    var waiting: WaitingFolder?
    let host: PaneHostViewController
    /// Index changes that arrived while this tab showed results in the background: caught up once it is shown.
    var missedIndexChanges: IndexChanges?
    /// The index was turned on or off while this tab was in the background.
    var missedIndexSwitch = false
    /// Where this tab goes when it is first shown (a restored search, Recents or Duplicates); going anywhere drops it.
    var deferred: Destination?

    init(location: URL, services: BrowserServices) {
        browser = BrowserViewController(services: services)
        opening = FolderOpenSession { [weak browser] in browser?.fetches.cancelDocumentOpen() }
        self.location = location.lexicallyStandardized
        destination = .folder(self.location)
        host = PaneHostViewController(browser: browser)
        browser.currentFolderEntry = { [weak self] in self?.folderEntry }
    }

    /// Somewhere new: what was under way for the old place stops.
    func navigate(to target: Destination) {
        opening.cancel()
        notices.stop()
        guard target != destination else { return }
        scopeBar?.unbind()
        destination = target
        navigationRevision += 1
        browser.cancelPendingActions()
        host.pathBar.cancelEditing()
    }

    /// The folder this visit's read found it to be: where a link or alias led.
    func settle(at folder: URL) {
        notices.stop()
        destination = .folder(folder)
        location = folder
    }

    func missIndexChanges(_ changes: IndexChanges) {
        var missed = missedIndexChanges ?? IndexChanges()
        missed.formUnion(changes)
        missedIndexChanges = missed
    }

    func tabWillHide() {
        browser.tabWillHide()
        opening.tabWillHide()
        notices.tabWillHide()
        scopeBar?.unbind()
    }

    func searchBar(at placement: PaneAccessory.Placement) -> SearchScopeBar {
        if let scopeBar, scopeBar.placement == placement { return scopeBar }
        scopeBar?.unbind()
        let next = SearchScopeBar(placement: placement)
        scopeBar = next
        return next
    }

    /// Stops what the pane is doing in the background (duplicate hashing, a folder scan): its window or the pane is
    /// closing.
    func stopBackgroundWork() {
        opening.cancel()
        notices.stop()
        scopeBar?.unbind()
        scopeBar = nil
        host.pathBar.stopBackgroundWork()
        browser.stopBackgroundWork()
        folderEntryRead?.cancel()
        search.stop()
    }

    /// Reads `url`'s entry for `folderEntry`, then `shown`; going elsewhere first drops it.
    func readFolderEntry(_ url: URL, then shown: @escaping () -> Void) {
        folderEntryRead?.cancel()
        folderEntry = nil
        folderEntryRead = Task { [weak self] in
            let entry = await FileEntry.read(url)
            guard !Task.isCancelled, let self else { return }
            folderEntry = entry
            folderEntryRead = nil
            shown()
        }
    }

    /// Short description for the pane header.
    var title: (text: String, symbol: String) {
        let described = deferred ?? destination
        switch described {
        case .folder(let url):
            let shown = (browser.mode == .columns ? columnLocation : nil) ?? url
            let name = Places.displayName(shown, copies: browser.services.copies, names: browser.services.folderNames)
            return (name, Trash.isTrash(shown) ? "trash" : "folder")
        case .search, .recents, .duplicates:
            let title = ResultsTitle(described)
            return (title?.window ?? "", title?.symbol ?? "")
        }
    }
}

/// A pane's browser plus, in dual-pane mode, a slim header that shows where it is and whether it has focus.
final class PaneHostViewController: NSViewController {
    let browser: BrowserViewController
    let pathBar: PathBar
    var onActivate: (() -> Void)?
    private let header: PaneHeaderView
    private let status: BrowserStatusView
    private let statusBar = NSView()
    private var underToolbar: NSLayoutConstraint?
    private var underHeader: NSLayoutConstraint?
    private var aboveBottom: NSLayoutConstraint?
    private var aboveStatus: NSLayoutConstraint?

    init(browser: BrowserViewController) {
        self.browser = browser
        let services = browser.services
        status = BrowserStatusView(clipboard: services.clipboard)
        pathBar = PathBar(preferences: services.preferences, places: services.places, index: services.index, copies: services.copies,
                          names: services.folderNames, clipboard: services.clipboard,
                          embedded: true)
        header = PaneHeaderView(pathBar: pathBar)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let root = NSView()
        ThemeStyle.bind(root, to: .content)
        ThemeStyle.bind(header, to: .content)
        ThemeStyle.bind(statusBar, to: .content)
        header.translatesAutoresizingMaskIntoConstraints = false
        header.isHidden = true
        header.onClick = { [weak self] in self?.onActivate?() }
        status.translatesAutoresizingMaskIntoConstraints = false
        let hairline = NSBox()
        hairline.boxType = .separator
        hairline.translatesAutoresizingMaskIntoConstraints = false
        statusBar.translatesAutoresizingMaskIntoConstraints = false
        statusBar.isHidden = true
        statusBar.addSubview(hairline)
        statusBar.addSubview(status)
        // The browser can restore a selection synchronously and ask this host to update its bars.
        // Give those callbacks the same root instead of entering loadView a second time.
        view = root
        addChild(browser)
        browser.view.translatesAutoresizingMaskIntoConstraints = false
        browser.view.clipsToBounds = true
        root.addSubview(browser.view)
        root.addSubview(header)
        root.addSubview(statusBar)
        NSLayoutConstraint.activate([
            header.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            header.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor),
            header.heightAnchor.constraint(equalToConstant: 30),
            browser.view.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            browser.view.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            statusBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            statusBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            statusBar.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            statusBar.heightAnchor.constraint(equalToConstant: 26),
            hairline.leadingAnchor.constraint(equalTo: statusBar.leadingAnchor),
            hairline.trailingAnchor.constraint(equalTo: statusBar.trailingAnchor),
            hairline.topAnchor.constraint(equalTo: statusBar.topAnchor),
            status.topAnchor.constraint(equalTo: statusBar.topAnchor),
            status.bottomAnchor.constraint(equalTo: statusBar.bottomAnchor),
            status.leadingAnchor.constraint(equalTo: statusBar.leadingAnchor),
            status.trailingAnchor.constraint(equalTo: statusBar.trailingAnchor),
        ])
        aboveBottom = browser.view.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        aboveStatus = browser.view.bottomAnchor.constraint(equalTo: statusBar.topAnchor)
        // Clip scrolling files below the toolbar instead of letting them show through gaps in its native glass.
        underToolbar = browser.view.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor)
        underHeader = browser.view.topAnchor.constraint(equalTo: header.bottomAnchor)
        updateBrowserInsets()
    }

    /// A per-pane status line (dual-pane mode), or nil to hide it.
    func setStatus(_ footer: BrowserFooter?) {
        loadViewIfNeeded()
        status.show(footer ?? BrowserFooter(), for: footer == nil ? nil : browser)
        statusBar.isHidden = footer == nil
        updateBrowserInsets()
    }

    func setHeader(visible: Bool, title: String, symbol: String, active: Bool, showsPathBar: Bool = false) {
        loadViewIfNeeded()
        header.isHidden = !visible
        header.configure(title: title, symbol: symbol, active: active, showsPathBar: showsPathBar)
        updateBrowserInsets()
    }

    var headerControls: PaneHeaderControls { header.controls }
    var showsHeader: Bool { !header.isHidden }

    private func updateBrowserInsets() {
        hold(header.isHidden ? underToolbar : underHeader, over: header.isHidden ? underHeader : underToolbar)
        hold(statusBar.isHidden ? aboveBottom : aboveStatus, over: statusBar.isHidden ? aboveStatus : aboveBottom)
    }

    /// Switches from one of two contradicting constraints to the other, letting go of the old one first: with both
    /// active for a moment, Auto Layout breaks one of the bar's own constraints to recover.
    private func hold(_ on: NSLayoutConstraint?, over off: NSLayoutConstraint?) {
        off?.isActive = false
        on?.isActive = true
    }
}

private final class PaneHeaderView: NSVisualEffectView, ColorThemeUpdating {
    var onClick: (() -> Void)?
    let controls = PaneHeaderControls()
    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private let pathBar: PathBar
    private let underline = NSView()

    init(pathBar: PathBar) {
        self.pathBar = pathBar
        super.init(frame: .zero)
        material = .headerView
        blendingMode = .withinWindow
        icon.symbolConfiguration = .init(pointSize: 11, weight: .semibold)
        label.font = .systemFont(ofSize: 12, weight: .semibold)
        label.lineBreakMode = .byTruncatingMiddle
        // A long folder name truncates instead of holding the pane (and the window) wider; the header is laid out even
        // while hidden.
        label.setContentCompressionResistancePriority(.init(100), for: .horizontal)
        pathBar.isHidden = true
        underline.wantsLayer = true
        for view in [icon, label, pathBar, underline] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        controls.attach(to: self, centeredOn: pathBar.centerYAnchor)
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
            label.trailingAnchor.constraint(lessThanOrEqualTo: controls.leadingAnchor, constant: -14),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            pathBar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            pathBar.trailingAnchor.constraint(equalTo: controls.leadingAnchor, constant: -4),
            pathBar.topAnchor.constraint(equalTo: topAnchor),
            pathBar.bottomAnchor.constraint(equalTo: underline.topAnchor),
            underline.leadingAnchor.constraint(equalTo: leadingAnchor),
            underline.trailingAnchor.constraint(equalTo: trailingAnchor),
            underline.bottomAnchor.constraint(equalTo: bottomAnchor),
            underline.heightAnchor.constraint(equalToConstant: 2),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func configure(title: String, symbol: String, active: Bool, showsPathBar: Bool) {
        label.stringValue = title
        setAccessibilityRole(.button)
        setAccessibilityLabel(active ? String(localized: "\(title), focused pane", comment: "Accessibility: the pane header; where the pane is")
                                     : String(localized: "\(title), pane", comment: "Accessibility: the pane header; where the pane is"))
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        label.textColor = active ? .labelColor : .secondaryLabelColor
        icon.contentTintColor = active ? ThemeStyle.accent : .tertiaryLabelColor
        icon.isHidden = showsPathBar
        label.isHidden = showsPathBar
        pathBar.isHidden = !showsPathBar
        if !showsPathBar, pathBar.isEditing { pathBar.cancelEditing() }
        pathBar.alphaValue = active || pathBar.isEditing ? 1 : 0.75
        isActive = active
        updateUnderline()
    }

    private var isActive = false

    private func updateUnderline() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            underline.layer?.backgroundColor = isActive ? ThemeStyle.accent.cgColor : NSColor.separatorColor.cgColor
        }
    }

    func updateColorTheme() {
        icon.contentTintColor = isActive ? ThemeStyle.accent : .tertiaryLabelColor
        updateUnderline()
    }

    /// Light or dark changed: the line's color is worked out again (a layer keeps the old one).
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateUnderline()
    }

    override func mouseDown(with event: NSEvent) {
        if !pathBar.isHidden {
            pathBar.onActivate?()
            pathBar.beginEditing()
        } else {
            onClick?()
        }
    }

    override func isAccessibilityElement() -> Bool {
        pathBar.isHidden && controls.accessory == nil
    }

    override func accessibilityPerformPress() -> Bool {
        onClick?()
        return true
    }
}

/// The first pane is on the left or, when stacked, at the top.
final class PaneContainerViewController: NSSplitViewController {
    static let snapDistance: CGFloat = 10
    private var restoringDivider = false

    init(first: NSViewController, stacked: Bool = false) {
        super.init(nibName: nil, bundle: nil)
        splitView = PaneSplitView()
        splitView.isVertical = !stacked
        splitView.dividerStyle = .thin
        add(first)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    var isStacked: Bool {
        get { !splitView.isVertical }
        set {
            guard newValue != isStacked else { return }
            splitView.isVertical = !newValue
            centerDivider()
        }
    }

    func add(_ host: NSViewController, at index: Int? = nil) {
        let item = NSSplitViewItem(viewController: host)
        insertSplitViewItem(item, at: index ?? splitViewItems.count)
        // Wait for the window's toolbar and status bars to settle.
        guard splitViewItems.count == 2 else { return }
        DispatchQueue.main.async { [weak self] in self?.centerDivider() }
    }

    private func centerDivider() {
        guard splitViewItems.count == 2 else { return }
        splitView.layoutSubtreeIfNeeded()
        splitView.setPosition(splitView.evenPosition, ofDividerAt: 0)
    }

    func remove(_ host: NSViewController) {
        guard let item = splitViewItems.first(where: { $0.viewController === host }) else { return }
        removeSplitViewItem(item)
    }

    /// Puts `host` on the other side of its neighbor. The divider stays where it is, and the neighbor never leaves the
    /// window, so it keeps the focus.
    func moveAcross(_ host: NSViewController) -> Bool {
        splitView.layoutSubtreeIfNeeded()
        guard splitViewItems.count == 2, splitView.arrangedSubviews.count == 2,
              let index = splitViewItems.firstIndex(where: { $0.viewController === host }) else { return false }
        let item = splitViewItems[index], first = splitView.arrangedSubviews[0].frame
        let divider = isStacked ? first.maxY : first.maxX
        removeSplitViewItem(item)
        insertSplitViewItem(item, at: 1 - index)
        splitView.layoutSubtreeIfNeeded()
        restoringDivider = true
        defer { restoringDivider = false }
        splitView.setPosition(divider, ofDividerAt: 0)
        return true
    }

    /// A window resize can leave the divider inside the snap range without the user dragging it there.
    override func splitView(_ splitView: NSSplitView, constrainSplitPosition proposed: CGFloat, ofSubviewAt index: Int) -> CGFloat {
        guard !restoringDivider else { return proposed }
        let even = splitView.evenPosition
        return abs(proposed - even) <= Self.snapDistance ? even : proposed
    }
}

private extension NSSplitView {
    /// Divide the space people see, excluding the toolbar above the first pane.
    var evenPosition: CGFloat { (isVertical ? bounds.midX : safeAreaRect.midY) - dividerThickness / 2 }
}

/// The line between the panes stays below the toolbar and above the shared status bar.
private final class PaneSplitView: NSSplitView {
    override func mouseDown(with event: NSEvent) {
        guard event.clickCount == 2, isOnDivider(event) else { return super.mouseDown(with: event) }
        setPosition(evenPosition, ofDividerAt: 0)
    }

    /// A click a pane doesn't handle comes here too.
    private func isOnDivider(_ event: NSEvent) -> Bool {
        guard arrangedSubviews.count == 2, let superview else { return false }
        return hitTest(superview.convert(event.locationInWindow, from: nil)) === self
    }

    override var dividerColor: NSColor { .separatorColor }

    override func drawDivider(in rect: NSRect) {
        let line = rect.intersection(safeAreaRect)
        guard !line.isEmpty else { return }
        super.drawDivider(in: line)
    }

    /// The toolbar, search bar and status bar can change either end of the line.
    private var drawnArea: NSRect?

    override func layout() {
        super.layout()
        guard drawnArea != safeAreaRect else { return }
        drawnArea = safeAreaRect
        needsDisplay = true
    }
}
