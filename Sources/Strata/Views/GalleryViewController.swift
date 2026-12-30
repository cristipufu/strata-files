import AppKit
import Quartz

/// Gallery view, like Finder's: a large preview of the selected item over a strip of thumbnails. ←/→ step through the
/// folder, Space opens Quick Look, Return renames (or opens, per Settings); typing filters, as everywhere else. Like
/// Finder's, something is always selected, so the preview always has something to show.
final class GalleryViewController: NSViewController, FileItemCollection, FileCollectionHost {
    let thumbnails: FileThumbnails
    let copies: CopyProviders
    let clipboard: Clipboard
    let statuses: FileStatuses
    weak var fileDelegate: FileCollectionViewDelegate?
    /// The folder shown; background drops go into it.
    var directory: URL?

    init(thumbnails: FileThumbnails, copies: CopyProviders, clipboard: Clipboard, statuses: FileStatuses,
         makeStrip: @MainActor (CopyProviders) -> GalleryStripView = GalleryStripView.init(copies:)) {
        self.thumbnails = thumbnails
        self.statuses = statuses
        self.copies = copies
        self.clipboard = clipboard
        strip = makeStrip(copies)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { return nil }

    private(set) var entries: [FileEntry] = []
    private var details: FileCollectionDetails?
    private var indexByKey: [FilePathKey: Int] = [:]
    let strip: GalleryStripView
    private let stripScroll = NSScrollView()
    private let layout = NSCollectionViewFlowLayout()
    private let previewBox = NSView()
    private let preview = QuickLookPreviewView(frame: .zero, style: .normal)
    let iconView = NSImageView()
    /// A title, so it ignores the file text size.
    private static let nameFont = NSFont.systemFont(ofSize: 15, weight: .semibold)
    private let nameLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")
    let dropHighlight = DropHighlightView()
    private var stripHeight: NSLayoutConstraint?
    private var lead: Int?
    private var anchor: Int?
    private(set) var previewWork: DispatchWorkItem?
    let previewAvailability = PreviewAvailability()
    private var previewTicket: FileThumbnails.Ticket?
    /// What the big preview shows (its entry, so a change to the file shows too).
    private(set) var previewed: FileEntry?

    isolated deinit {
        previewWork?.cancel()
        previewAvailability.cancel()
        thumbnails.cancel(previewTicket)
    }

    func stopBackgroundWork() {
        previewWork?.cancel()
        previewAvailability.cancel()
        previewWork = nil
        thumbnails.cancel(previewTicket)
        previewTicket = nil
        preview.clear()
        previewed = nil
    }
    private(set) lazy var selectionReports = SelectionReports(self)
    private var renameField: InlineRenameField?
    private var deferredEntries: [FileEntry]?
    /// Opens the folder a drag rests on.
    lazy var springLoader = SpringLoader(view: strip, frame: { [weak self] folder in
        guard let self, let index = indexByKey[folder.fileViewKey] else { return nil }
        return strip.frameForItem(at: index)
    }, open: { [weak self] folder, drag in
        guard let self, indexByKey[folder.fileViewKey] != nil else { return }
        fileDelegate?.fileView(self, springLoad: folder, drag: drag)
    })

    static let thumbnailSize: CGFloat = 64
    private static let itemSide = thumbnailSize + 12

    var focusView: NSView { strip }

    override func loadView() {
        configureStrip()
        configurePreview()
        configureLabels()
        updatePreviewInfo(for: nil)
        let root = GalleryRootView()
        root.controller = self
        root.wantsLayer = true
        layOut(in: root)
        updateStripHeight()
        view = root
        root.registerForDraggedTypes(FileDrop.types)
        clipboard.notifications.addObserver(self, selector: #selector(clipboardChanged), name: .clipboardChanged, object: clipboard)
        NotificationCenter.default.addObserver(self, selector: #selector(scrollerStyleChanged), name: NSScroller.preferredScrollerStyleDidChangeNotification,
                                               object: nil)
    }

    /// The strip of thumbnails along the bottom, horizontal, selectable and a drag source.
    private func configureStrip() {
        layout.scrollDirection = .horizontal
        layout.itemSize = NSSize(width: Self.itemSide, height: Self.itemSide)
        layout.minimumInteritemSpacing = 6
        layout.minimumLineSpacing = 6
        layout.sectionInset = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)

        strip.collectionViewLayout = layout
        strip.dataSource = self
        strip.delegate = self
        strip.isSelectable = true
        strip.allowsMultipleSelection = true
        strip.allowsEmptySelection = false
        strip.backgroundColors = [.clear]
        strip.register(GalleryThumbnailItem.self, forItemWithIdentifier: GalleryThumbnailItem.identifier)
        strip.setAccessibilityLabel(String(localized: "Gallery", comment: "View mode: items in a gallery"))
        strip.host = self

        stripScroll.documentView = strip
        stripScroll.hasHorizontalScroller = true
        stripScroll.autohidesScrollers = true
        stripScroll.drawsBackground = false
        stripScroll.verticalScrollElasticity = .none
        stripScroll.translatesAutoresizingMaskIntoConstraints = false
    }

    /// The box the chosen item's preview or icon fills.
    private func configurePreview() {
        previewBox.translatesAutoresizingMaskIntoConstraints = false
        preview.translatesAutoresizingMaskIntoConstraints = false
        preview.isHidden = true
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.setAccessibilityElement(false)
        previewBox.addSubview(preview)
        previewBox.addSubview(iconView)
    }

    /// The chosen item's name and details below its preview.
    private func configureLabels() {
        nameLabel.font = Self.nameFont
        nameLabel.alignment = .center
        nameLabel.lineBreakMode = .byTruncatingMiddle
        // Not selectable: a click there mustn't take the keyboard away from the strip.
        nameLabel.isSelectable = false
        nameLabel.translatesAutoresizingMaskIntoConstraints = false
        detailLabel.font = .systemFont(ofSize: 12)
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.alignment = .center
        detailLabel.lineBreakMode = .byTruncatingTail
        detailLabel.translatesAutoresizingMaskIntoConstraints = false
        // The labels span the gallery, so they mustn't size it: below the panes' holding priority (250), a long name
        // truncates instead of holding the pane wider, and a short one doesn't pull it back narrower after the divider
        // between two panes is dragged (a label hugs its text at 251).
        for label in [nameLabel, detailLabel] {
            label.setContentCompressionResistancePriority(.init(200), for: .horizontal)
            label.setContentHuggingPriority(.init(200), for: .horizontal)
        }
    }

    /// Preview, labels, a separator and the strip from top to bottom, and the drop highlight over them all.
    private func layOut(in root: GalleryRootView) {
        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false
        dropHighlight.translatesAutoresizingMaskIntoConstraints = false
        dropHighlight.isHidden = true

        for subview in [previewBox, nameLabel, detailLabel, separator, stripScroll, dropHighlight] as [NSView] { root.addSubview(subview) }
        let guide = root.safeAreaLayoutGuide
        // The icon fills what it can of the box, square, up to 256 points (above the image's own small size, which
        // the view would otherwise hug). Below the panes' holding priority: the icon shrinks with a narrow pane rather
        // than holding the divider (or the window) wider.
        let preferredIcon = iconView.widthAnchor.constraint(equalToConstant: 256)
        preferredIcon.priority = NSLayoutConstraint.Priority(200)
        iconView.setContentHuggingPriority(.init(1), for: .horizontal)
        iconView.setContentHuggingPriority(.init(1), for: .vertical)
        iconView.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        iconView.setContentCompressionResistancePriority(.init(1), for: .vertical)
        let height = stripScroll.heightAnchor.constraint(equalToConstant: 0)
        stripHeight = height
        NSLayoutConstraint.activate([
            previewBox.topAnchor.constraint(equalTo: guide.topAnchor, constant: 16),
            previewBox.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 24),
            previewBox.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -24),
            preview.leadingAnchor.constraint(equalTo: previewBox.leadingAnchor),
            preview.trailingAnchor.constraint(equalTo: previewBox.trailingAnchor),
            preview.topAnchor.constraint(equalTo: previewBox.topAnchor),
            preview.bottomAnchor.constraint(equalTo: previewBox.bottomAnchor),
            iconView.centerXAnchor.constraint(equalTo: previewBox.centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: previewBox.centerYAnchor),
            iconView.widthAnchor.constraint(equalTo: iconView.heightAnchor),
            iconView.widthAnchor.constraint(lessThanOrEqualTo: previewBox.widthAnchor, multiplier: 0.8),
            iconView.heightAnchor.constraint(lessThanOrEqualTo: previewBox.heightAnchor, multiplier: 0.9),
            iconView.widthAnchor.constraint(lessThanOrEqualToConstant: 256),
            preferredIcon,
            nameLabel.topAnchor.constraint(equalTo: previewBox.bottomAnchor, constant: 10),
            nameLabel.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 24),
            nameLabel.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -24),
            detailLabel.topAnchor.constraint(equalTo: nameLabel.bottomAnchor, constant: 2),
            detailLabel.leadingAnchor.constraint(equalTo: nameLabel.leadingAnchor),
            detailLabel.trailingAnchor.constraint(equalTo: nameLabel.trailingAnchor),
            separator.topAnchor.constraint(equalTo: detailLabel.bottomAnchor, constant: 12),
            separator.leadingAnchor.constraint(equalTo: guide.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
            stripScroll.topAnchor.constraint(equalTo: separator.bottomAnchor),
            stripScroll.leadingAnchor.constraint(equalTo: guide.leadingAnchor),
            stripScroll.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
            stripScroll.bottomAnchor.constraint(equalTo: guide.bottomAnchor),
            height,
            dropHighlight.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 3),
            dropHighlight.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -3),
            dropHighlight.topAnchor.constraint(equalTo: guide.topAnchor, constant: 3),
            dropHighlight.bottomAnchor.constraint(equalTo: guide.bottomAnchor, constant: -3),
        ])
    }

    /// Room for a row of thumbnails, plus a scroller when they're always shown.
    private func updateStripHeight() {
        let scroller = NSScroller.preferredScrollerStyle == .legacy ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) : 0
        stripHeight?.constant = Self.itemSide + 16 + 12 + scroller
    }

    @objc private func scrollerStyleChanged() { updateStripHeight() }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        // A movie mustn't play on (or hold its file) once the gallery isn't shown.
        previewWork?.cancel()
        previewAvailability.cancel()
        thumbnails.cancel(previewTicket)
        previewTicket = nil
        preview.clear()
        previewed = nil
    }

    /// The preview of the item in front, which leaving the window stopped.
    func reattached() {
        schedulePreview(now: true)
    }

    // MARK: - Content

    func apply(_ content: FileCollectionContent, metadata: FileCollectionMetadata, animated: Bool) {
        if directory?.fileViewKey != content.directory?.fileViewKey {
            cancelRename()
            strip.allowsEmptySelection = false
        }
        directory = content.directory
        details = content.details
        setEntries(content.entries, incremental: !content.complete || hasPartialListing)
        hasPartialListing = !content.complete
    }

    /// Shows `entries` in order, keeping the selection for items still there (or the first item).
    private var hasPartialListing = false
    func setEntries(_ entries: [FileEntry], incremental: Bool = false) {
        loadViewIfNeeded()
        if renameField != nil {
            deferredEntries = entries
            return
        }
        let selection = Set(selectedURLs)
        let viewport = CollectionViewport.capture(strip) { entryIndex(at: $0).map { self.entries[$0].fileViewKey } }
        let leadURL = lead.flatMap { $0 < self.entries.count ? self.entries[$0].url : nil }
        strip.applySnapshot(from: self.entries, to: entries, incremental: incremental) {
            self.entries = entries
            indexByKey.removeAll(keepingCapacity: true)
            for (i, entry) in entries.enumerated() { indexByKey[entry.fileViewKey] = i }
        }
        var kept = selection.compactMap { indexByKey[$0.fileViewKey] }
        if kept.isEmpty, !entries.isEmpty, !strip.allowsEmptySelection { kept = [0] }
        strip.selectionIndexPaths = Set(kept.map { IndexPath(item: $0, section: 0) })
        let newLead = leadURL.flatMap { indexByKey[$0.fileViewKey] } ?? kept.min()
        // A refresh (a download growing, say) leaves the strip where you scrolled it.
        if leadURL.flatMap({ indexByKey[$0.fileViewKey] }) == nil, let newLead { scrollToItem(newLead) }
        else { viewport?.restore(in: strip) { indexByKey[$0].map { IndexPath(item: $0, section: 0) } } }
        lead = newLead
        anchor = lead
        reportSelection()
    }

    var selectedItemCount: Int { strip.selectionIndexPaths.count }

    var selectedEntries: [FileEntry] {
        strip.selectionIndexPaths.compactMap(entryIndex).sorted().map { entries[$0] }
    }

    func select(_ urls: [URL], scroll: Bool = true) {
        setSelection(urls, scroll: scroll, confirming: true)
    }

    func restoreSelection(_ urls: [URL], scroll: Bool) {
        setSelection(urls, scroll: scroll, confirming: false)
    }

    /// When no requested item is here, keep a preview without claiming the user chose it.
    private func setSelection(_ urls: [URL], scroll: Bool, confirming: Bool) {
        var indexes = urls.compactMap { indexByKey[$0.fileViewKey] }
        let found = !indexes.isEmpty
        if found { strip.allowsEmptySelection = false }
        if strip.allowsEmptySelection, !found { return }
        if !found, !entries.isEmpty { indexes = [lead.map { min($0, entries.count - 1) } ?? 0] }
        strip.selectionIndexPaths = Set(indexes.map { IndexPath(item: $0, section: 0) })
        lead = indexes.first
        anchor = lead
        if scroll, let first = indexes.min() { scrollToItem(first) }
        reportSelection(confirming: confirming && found)
    }

    func screenRect(for url: URL) -> NSRect? {
        guard let window = view.window else { return nil }
        // Quick Look grows out of the big preview (the icon, when that's what shows) for the item in front.
        if previewed?.url == url {
            let shown: NSView = preview.isHidden ? iconView : preview
            return window.convertToScreen(shown.convert(shown.bounds, to: nil))
        }
        guard let index = index(of: url), let item = strip.item(at: IndexPath(item: index, section: 0)) else { return nil }
        let rect = item.view.convert(item.view.bounds, to: nil)
        guard strip.visibleRect.intersects(strip.convert(rect, from: nil)) else { return nil }
        return window.convertToScreen(rect)
    }

    func index(of url: URL) -> Int? { indexByKey[url.fileViewKey] }

    // MARK: - Rename (the name under the preview)

    func cancelRename() {
        renameField?.cancel()
    }

    @discardableResult
    func beginRename(_ url: URL, commit: ((String) -> Void)?) -> Bool {
        guard let (_, entry) = prepareRename(url) else { return false }
        schedulePreview(now: true)
        let field = InlineRenameField(name: entry.name, isFolder: entry.isFolder, centered: true, wraps: false,
                                      font: Self.nameFont)
        view.layoutSubtreeIfNeeded()
        let frame = nameLabel.frame
        let width = min(max(frame.width * 0.6, 240), frame.width)
        field.frame = NSRect(x: frame.midX - width / 2, y: frame.minY - 3, width: width, height: frame.height + 6)
        nameLabel.isHidden = true
        field.onCommit = commit ?? { [weak self] name in
            guard let self, name != entry.name else { return }
            fileDelegate?.fileView(self, rename: entry, to: name)
        }
        field.onEnd = { [weak self] in
            guard let self else { return }
            nameLabel.isHidden = false
            renameField = nil
            view.window?.makeFirstResponder(strip)
            if let deferred = deferredEntries {
                deferredEntries = nil
                setEntries(deferred)
            }
        }
        view.addSubview(field)
        renameField = field
        field.begin(in: view.window)
        return true
    }

    // MARK: - Decorations

    @objc private func clipboardChanged() { refreshVisibleItems() }

    /// Redraws the thumbnails' dimming, plates and badges (clipboard, git, focus, appearance), optionally re-reading thumbnails.
    func refreshVisibleItems(reconfigure: Bool = false, paths: Set<String>? = nil) {
        for case let item as GalleryThumbnailItem in strip.visibleItems() {
            if let paths, !paths.contains(item.entry?.url.path ?? "") { continue }
            if let entry = item.entry {
                if reconfigure {
                    configure(item, with: entry)
                } else {
                    item.dimmed = isDimmed(entry)
                }
            }
            item.emphasized = strip.isEmphasized
        }
        if reconfigure, paths == nil || previewed.map({ paths?.contains($0.url.path) == true }) == true {
            schedulePreview(now: true, force: true)
        }
    }

    private func configure(_ item: GalleryThumbnailItem, with entry: FileEntry) {
        item.onThumbnail = { [weak self] entry, image in
            guard let self, self.previewed == entry, self.preview.isHidden else { return }
            self.iconView.image = image
        }
        item.configure(entry, size: Self.thumbnailSize, scale: view.window?.backingScaleFactor ?? 2,
                       thumbnails: thumbnails, cloud: statuses.cloud.status(for: entry.url))
        item.dimmed = isDimmed(entry)
        item.emphasized = strip.isEmphasized
    }

    private func isDimmed(_ entry: FileEntry) -> Bool {
        entry.isHidden || clipboard.isCut(entry.url) || statuses.dimsIgnored(entry.url)
    }

    // MARK: - Preview

    /// Shows the item in front large, once the selection settles (arrowing through a folder shouldn't render every
    /// file); its thumbnail stands in meanwhile.
    private func schedulePreview(now: Bool = false, force: Bool = false) {
        let entry = lead.flatMap { $0 < entries.count ? entries[$0] : nil } ?? selectedEntries.first
        updatePreviewInfo(for: entry)
        let canThumbnail = entry.map { thumbnails.canThumbnail($0) } ?? false
        let fallback = entry.map { thumbnails.icon(for: $0) }
        let stalePlaceholder = !canThumbnail && (!preview.isHidden || iconView.image !== fallback)
        let staleThumbnail = canThumbnail && preview.isHidden && iconView.image === fallback
        guard force || entry != previewed || stalePlaceholder || staleThumbnail else { return }
        previewWork?.cancel()
        previewAvailability.cancel()
        thumbnails.cancel(previewTicket)
        previewTicket = nil
        let sameItem = entry?.url == previewed?.url
        previewed = entry
        guard let entry else {
            preview.clear()
            preview.isHidden = true
            iconView.image = nil
            return
        }
        // The same file, changed: Quick Look reads it again, if it may still show it.
        if sameItem, !preview.isHidden, canThumbnail,
           preview.refreshPreviewItem(size: entry.size, contentType: entry.contentType) { return }
        let scale = view.window?.backingScaleFactor ?? 2
        let cached = canThumbnail ? thumbnails.cached(entry, size: 256, scale: scale)
            ?? thumbnails.cached(entry, size: Self.thumbnailSize, scale: scale) : nil
        iconView.image = cached?.image ?? fallback
        iconView.isHidden = false
        preview.clear()
        preview.isHidden = true
        if canThumbnail, cached?.exact != true, !thumbnails.hasFailed(entry, size: 256, scale: scale) {
            previewTicket = thumbnails.request(entry, size: 256, scale: scale) { [weak self] image in
                guard let self, self.previewed == entry, self.preview.isHidden else { return }
                self.previewTicket = nil
                self.iconView.image = image
            }
        }
        // Folders and apps show their icon; an item only in the cloud isn't downloaded just to be looked at.
        guard !entry.isFolder, canThumbnail else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.previewed == entry, self.thumbnails.canThumbnail(entry) else { return }
                self.previewAvailability.check(entry) { [weak self] local in
                    guard local, let self, self.previewed == entry, self.thumbnails.canThumbnail(entry),
                          self.preview.show(entry.url, size: entry.size, contentType: entry.contentType) else { return }
                    self.preview.isHidden = false
                    self.iconView.isHidden = true
                }
            }
        }
        previewWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (now ? 0 : 0.12), execute: work)
    }

    // MARK: - Selection

    private func updatePreviewInfo(for entry: FileEntry?) {
        previewBox.isHidden = entry == nil
        nameLabel.isHidden = entry == nil || renameField != nil
        detailLabel.isHidden = entry == nil
        nameLabel.stringValue = entry?.displayName ?? ""
        nameLabel.setAccessibilityLabel(entry?.displayName)
        guard let entry else { detailLabel.stringValue = ""; detailLabel.toolTip = nil; return }
        var detail = [entry.kind]
        if let size = entry.size, !entry.isDirectory { detail.append(Format.bytes(size)) }
        if let modified = entry.modified { detail.append(Format.longDate(modified)) }
        let context = details?.text(for: entry)
        if let context { detail.append(context) }
        detailLabel.stringValue = detail.joined(separator: " · ")
        detailLabel.toolTip = details?.toolTip(for: entry)
    }

    /// A click or key can confirm the item Gallery already put in front, even when its URL hasn't changed.
    private func reportSelection(confirming: Bool = false) {
        schedulePreview()
        if confirming { selectionReports.now() }
        else { selectionReports.soon() }
    }

    private func scrollToItem(_ index: Int) {
        guard index < entries.count else { return }
        strip.layoutSubtreeIfNeeded()
        if let frame = strip.layoutAttributesForItem(at: IndexPath(item: index, section: 0))?.frame {
            strip.scrollToVisible(frame.insetBy(dx: -24, dy: 0))
        }
    }

    func toggleKeyboardItem(at index: Int) {
        guard let path = keyboardPath(at: index) else { return }
        var selection = strip.selectionIndexPaths
        selection.formSymmetricDifference([path])
        // An explicitly cleared selection survives thumbnail and listing refreshes.
        strip.allowsEmptySelection = selection.isEmpty
        strip.selectionIndexPaths = selection
        lead = Self.lead(index, keptIn: strip.selectionIndexPaths, index: entryIndex)
        anchor = lead
        reportSelection(confirming: true)
    }

    /// ←/→ (and Home/End) step through the folder; Shift extends the selection from the anchor.
    fileprivate func move(by step: Int, extend: Bool) {
        guard !entries.isEmpty else { return }
        let current = lead ?? strip.selectionIndexPaths.compactMap(entryIndex).max()
        let next: Int = switch step {
        case Int.min: 0
        case Int.max: entries.count - 1
        default: current.map { min(max($0 + step, 0), entries.count - 1) } ?? 0
        }
        if extend {
            let anchor = self.anchor ?? current ?? next
            self.anchor = anchor
            strip.selectionIndexPaths = Set((min(anchor, next)...max(anchor, next)).map { IndexPath(item: $0, section: 0) })
        } else {
            anchor = next
            strip.selectionIndexPaths = [IndexPath(item: next, section: 0)]
        }
        lead = next
        strip.allowsEmptySelection = false
        scrollToItem(next)
        reportSelection(confirming: true)
    }

    fileprivate func openSelection() {
        let selected = selectedEntries
        guard !selected.isEmpty else { return }
        fileDelegate?.fileView(self, open: selected)
    }

    /// ⌘-double-click on a folder: it opens in a new tab, if tabs are kept in panes. `point` is in the strip's coordinates.
    func openFolderInNewTab(at point: NSPoint) -> Bool {
        guard let path = strip.indexPathForItem(at: point), let index = entryIndex(at: path), entries[index].isFolder else { return false }
        return fileDelegate?.fileView(self, openInNewTab: entries[index].url) == true
    }

    /// `point` is in the strip's coordinates.
    func doubleClicked(at point: NSPoint) {
        if strip.indexPathForItem(at: point) != nil { openSelection() }
        else { backgroundDoubleClicked() }
    }

    @discardableResult
    fileprivate func backgroundDoubleClicked() -> Bool {
        fileDelegate?.fileViewDoubleClickedBackground(self) ?? false
    }

    func handleKey(_ key: FileViewKey) -> Bool {
        if fileDelegate?.fileView(self, handle: key) == true { return true }
        if key == .returnKey { openSelection(); return true }
        return false
    }

    /// A preview refers to the current item. Only empty space in the strip is a folder background.
    fileprivate func contextMenu(at index: Int?, background: Bool) -> NSMenu? {
        if let index {
            let path = IndexPath(item: index, section: 0)
            guard entries.indices.contains(index), let cell = strip.item(at: path) as? GalleryThumbnailItem,
                  cell.entry == entries[index] else { return nil }
            if !strip.selectionIndexPaths.contains(path) {
                strip.selectionIndexPaths = [path]
                strip.allowsEmptySelection = false
                lead = index
                anchor = index
            }
        }
        schedulePreview()
        return contextMenuForSelection(background: background)
    }

    /// A click moves the item in front to the clicked one (not the last of the selection).
    func noteClick(at index: Int, extending: Bool) {
        guard entries.indices.contains(index) else { return }
        lead = index
        strip.allowsEmptySelection = strip.selectionIndexPaths.isEmpty
        if !extending { anchor = index }
        reportSelection(confirming: true)
    }

    func focusChanged() { refreshVisibleItems() }

    // MARK: - Drops

    fileprivate func validateBackgroundDrop(_ info: NSDraggingInfo) -> NSDragOperation {
        springLoader.hover(nil, drag: info.draggingSequenceNumber)
        return dropIntoFolderShown(FileDrop.urls(info, copies: copies), info: info)
    }

    fileprivate func acceptBackgroundDrop(_ info: NSDraggingInfo) -> Bool {
        endDrop()
        return fileDelegate?.fileView(self, drop: FileDrop.urls(info, copies: copies), onto: nil, info: info) ?? false
    }
}

// MARK: - Strip data source and delegate

extension GalleryViewController: NSCollectionViewDataSource, NSCollectionViewDelegate {
    func numberOfSections(in collectionView: NSCollectionView) -> Int { 1 }

    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
        section == 0 ? entries.count : 0
    }

    func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
        guard indexPath.count == 2, indexPath.section == 0, entries.indices.contains(indexPath.item) else {
            return NSCollectionViewItem()
        }
        let item = collectionView.makeItem(withIdentifier: GalleryThumbnailItem.identifier, for: indexPath)
        if let item = item as? GalleryThumbnailItem {
            configure(item, with: entries[indexPath.item])
        }
        return item
    }

    func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) {
        reportSelection()
    }

    func collectionView(_ collectionView: NSCollectionView, didDeselectItemsAt indexPaths: Set<IndexPath>) {
        lead = Self.lead(lead, keptIn: strip.selectionIndexPaths, index: entryIndex)
        reportSelection()
    }

    func collectionView(_ collectionView: NSCollectionView, canDragItemsAt indexPaths: Set<IndexPath>, with event: NSEvent) -> Bool {
        renameField == nil
    }

    func collectionView(_ collectionView: NSCollectionView, pasteboardWriterForItemAt indexPath: IndexPath) -> NSPasteboardWriting? {
        pasteboardWriter(at: indexPath)
    }

    func collectionView(_ collectionView: NSCollectionView, validateDrop draggingInfo: NSDraggingInfo,
                        proposedIndexPath: AutoreleasingUnsafeMutablePointer<NSIndexPath>,
                        dropOperation: UnsafeMutablePointer<NSCollectionView.DropOperation>) -> NSDragOperation {
        validateDrop(draggingInfo, proposedIndexPath: proposedIndexPath, dropOperation: dropOperation)
    }

    func collectionView(_ collectionView: NSCollectionView, acceptDrop draggingInfo: NSDraggingInfo,
                        indexPath: IndexPath, dropOperation: NSCollectionView.DropOperation) -> Bool {
        acceptDrop(draggingInfo, indexPath: indexPath, dropOperation: dropOperation)
    }
}

// MARK: - Views

/// The gallery's background takes drops into the folder shown; its context menu is the item in front's.
final class GalleryRootView: NSView {
    fileprivate weak var controller: GalleryViewController?

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        controller?.validateBackgroundDrop(sender) ?? []
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        controller?.validateBackgroundDrop(sender) ?? []
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        controller?.endDrop()
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        DragFacts.end(sender)
        controller?.endDrop()
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        controller?.acceptBackgroundDrop(sender) ?? false
    }

    /// Clicks the preview or its controls don't handle reach this view too; only one that hit it is the background.
    override func mouseDown(with event: NSEvent) {
        if handlesControlClick(event) { return }
        if event.clickCount == 2, let superview, hitTest(superview.convert(event.locationInWindow, from: nil)) === self,
           controller?.backgroundDoubleClicked() == true { return }
        super.mouseDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let controller, controller.strip.focusForFileContextMenu() else { return nil }
        return controller.contextMenu(at: nil, background: false)
    }

    // The background is worked out as it's drawn, in this view's light or dark: a color worked out when the gallery
    // was made could be the other one (made before the Mac switched to dark, say), and nothing would put it right.
    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance { layer?.backgroundColor = ThemeStyle.surface(.content).cgColor }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
        controller?.refreshVisibleItems()
    }
}

/// The thumbnail strip: keys go where the list sends them (typing filters, Space previews, Return renames or opens).
class GalleryStripView: FileCollectionView {
    fileprivate var controller: GalleryViewController? { host as? GalleryViewController }

    override func move(for keyCode: UInt16, plain: Bool, extend: Bool) -> Bool {
        let step: Int? = switch keyCode {
        case KeyCode.leftArrow where plain, KeyCode.upArrow where plain: -1
        case KeyCode.rightArrow where plain, KeyCode.downArrow where plain: 1
        case KeyCode.home: Int.min
        case KeyCode.end: Int.max
        default: nil
        }
        guard let step, let controller else { return false }
        controller.move(by: step, extend: extend)
        return true
    }

    override func mouseDown(with event: NSEvent) {
        if handlesControlClick(event) { return }
        let point = convert(event.locationInWindow, from: nil)
        if event.isCommandDoubleClick, controller?.openFolderInNewTab(at: point) == true { return }
        super.mouseDown(with: event)
        if let controller, let path = indexPathForItem(at: point), let index = controller.entryIndex(at: path) {
            controller.noteClick(at: index, extending: event.modifierFlags.contains(.shift))
        }
        if event.clickCount == 2 { controller?.doubleClicked(at: point) }
    }

    /// A mouse wheel (vertical) scrolls the strip sideways.
    override func scrollWheel(with event: NSEvent) {
        guard event.scrollingDeltaX == 0, event.scrollingDeltaY != 0, let clip = enclosingScrollView?.contentView else {
            return super.scrollWheel(with: event)
        }
        var origin = clip.bounds.origin
        origin.x -= event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 1 : 12)
        origin.x = min(max(origin.x, 0), max(bounds.width - clip.bounds.width, 0))
        clip.scroll(to: origin)
        enclosingScrollView?.reflectScrolledClipView(clip)
    }

    override func rightMouseDown(with event: NSEvent) { showFileContextMenu(for: event) }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard focusForFileContextMenu(), let controller else { return nil }
        guard let path = indexPathForItem(at: convert(event.locationInWindow, from: nil)) else {
            return controller.contextMenu(at: nil, background: true)
        }
        guard let index = controller.entryIndex(at: path) else { return nil }
        return controller.contextMenu(at: index, background: false)
    }
}

/// One thumbnail in the strip, on a rounded plate when selected (or when a drop would go into it).
final class GalleryThumbnailItem: NSCollectionViewItem {
    static let identifier = NSUserInterfaceItemIdentifier("GalleryThumbnail")

    private(set) var entry: FileEntry?
    private let thumbnail = NSImageView()
    private let cloudBadge = CloudBadge()
    private var thumbnails: FileThumbnails?
    private var ticket: FileThumbnails.Ticket?
    var onThumbnail: ((FileEntry, NSImage) -> Void)?

    isolated deinit { thumbnails?.cancel(ticket) }

    var dimmed = false {
        didSet { thumbnail.alphaValue = dimmed ? 0.45 : 1 }
    }

    var emphasized = false {
        didSet { updatePlate() }
    }

    override var isSelected: Bool {
        didSet { updatePlate() }
    }

    override var highlightState: NSCollectionViewItem.HighlightState {
        didSet { updatePlate() }
    }

    override func loadView() {
        let root = GalleryThumbnailView()
        root.item = self
        root.wantsLayer = true
        root.layer?.cornerRadius = 8
        root.layer?.cornerCurve = .continuous
        root.setAccessibilityElement(true)
        root.setAccessibilityRole(.image)
        thumbnail.imageScaling = .scaleProportionallyUpOrDown
        thumbnail.translatesAutoresizingMaskIntoConstraints = false
        thumbnail.unregisterDraggedTypes()
        thumbnail.setAccessibilityElement(false)
        root.addSubview(thumbnail)
        cloudBadge.drawsBacking = true
        cloudBadge.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(cloudBadge)
        NSLayoutConstraint.activate([
            cloudBadge.topAnchor.constraint(equalTo: root.topAnchor, constant: 2),
            cloudBadge.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 2),
            cloudBadge.widthAnchor.constraint(equalToConstant: 19),
            cloudBadge.heightAnchor.constraint(equalToConstant: 19),
            thumbnail.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 6),
            thumbnail.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -6),
            thumbnail.topAnchor.constraint(equalTo: root.topAnchor, constant: 6),
            thumbnail.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -6),
        ])
        view = root
        imageView = thumbnail
    }

    func configure(_ entry: FileEntry, size: CGFloat, scale: CGFloat, thumbnails: FileThumbnails, cloud: CloudStatus?) {
        self.thumbnails?.cancel(ticket)
        self.thumbnails = thumbnails
        ticket = nil
        self.entry = entry
        cloudBadge.status = cloud
        let label = [entry.displayName, cloudBadge.shownLabel].compactMap { $0 }.joined(separator: ", ")
        view.setAccessibilityLabel(label)
        view.toolTip = label
        let canThumbnail = thumbnails.canThumbnail(entry)
        let cached = canThumbnail ? thumbnails.cached(entry, size: size, scale: scale) : nil
        thumbnail.image = cached?.image ?? thumbnails.icon(for: entry)
        guard canThumbnail, cached?.exact != true, !thumbnails.hasFailed(entry, size: size, scale: scale) else { return }
        ticket = thumbnails.request(entry, size: size, scale: scale) { [weak self] image in
            guard let self, self.entry == entry else { return }
            self.ticket = nil
            self.thumbnail.image = image
            self.onThumbnail?(entry, image)
        }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        thumbnails?.cancel(ticket)
        ticket = nil
        entry = nil
        cloudBadge.status = nil
        view.toolTip = nil
        view.setAccessibilityLabel(nil)
        onThumbnail = nil
    }

    fileprivate func updatePlate() {
        let themed = ThemeStyle.options.palette != .system && !ThemeStyle.highContrast
            && !view.effectiveAppearance.isHighContrast
        let color: NSColor
        if highlightState == .asDropTarget {
            color = ThemeStyle.accent.withAlphaComponent(0.35)
        } else if isSelected {
            // A thumbnail has no white label to support: use the same adaptive plate as Icons.
            color = themed ? ThemeStyle.iconSelection : ThemeStyle.selection(emphasized: emphasized)
        } else {
            color = .clear
        }
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            view.layer?.backgroundColor = color.cgColor
        }
    }
}

/// Keeps the plate's color right when the appearance changes (light, dark).
final class GalleryThumbnailView: NSView, ColorThemeUpdating {
    fileprivate weak var item: GalleryThumbnailItem?

    func updateColorTheme() { item?.updatePlate() }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        item?.updatePlate()
    }
}
