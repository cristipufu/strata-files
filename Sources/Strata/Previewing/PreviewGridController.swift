import AppKit

/// Container nodes retain their tree identity. An index sheet creates a file row only when the collection asks for it.
enum PreviewGridItems: @MainActor RandomAccessCollection {
    case nodes([PreviewItem])
    case files([FileEntry])

    var startIndex: Int { 0 }
    var endIndex: Int {
        switch self {
        case .nodes(let nodes): nodes.count
        case .files(let files): files.count
        }
    }

    func index(at path: IndexPath) -> Int? {
        guard path.count == 2, path.section == 0, indices.contains(path.item) else { return nil }
        return path.item
    }

    func matches(_ item: PreviewItem, at index: Int) -> Bool {
        guard indices.contains(index) else { return false }
        switch self {
        case .nodes(let nodes): return nodes[index] === item
        case .files(let files): return files[index] == item.entry
        }
    }

    subscript(position: Int) -> PreviewItem {
        switch self {
        case .nodes(let nodes): nodes[position]
        case .files(let files): PreviewItem(.file(files[position]))
        }
    }
}

/// Native collection selection and scrolling, fed by the same ordered preview items as List.
@MainActor final class PreviewGridController: NSViewController, NSCollectionViewDataSource, NSCollectionViewDelegate {
    var archiveThumbnails: PreviewArchiveThumbnails?
    let collection = PreviewCollectionView()
    let layout = GridLayout()
    private let scroll = NSScrollView()
    private let preferences: Prefs
    private let thumbnails: FileThumbnails
    private let requests: PreviewThumbnails
    private(set) var items = PreviewGridItems.nodes([])
    private var applying = false
    private var isClosed = false
    private var isActive = false
    private var presentation = 0
    var onSelection: ((PreviewItem?) -> Void)?
    var onActivate: ((PreviewItem) -> Void)?
    var onClose: (() -> Void)?
    var onContextMenu: (() -> NSMenu?)?
    var onDrag: ((PreviewItem) -> NSPasteboardWriting?)?

    init(preferences: Prefs, thumbnails: FileThumbnails) {
        self.preferences = preferences
        self.thumbnails = thumbnails
        requests = PreviewThumbnails(thumbnails: thumbnails)
        super.init(nibName: nil, bundle: nil)
        layout.metrics = GridMetrics(iconSize: preferences.previewIconSize, typography: FileViewTypography(preferences: preferences))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        collection.collectionViewLayout = layout
        collection.autoresizingMask = [.width]
        collection.dataSource = self
        collection.delegate = self
        collection.isSelectable = true
        collection.setDraggingSourceOperationMask(.copy, forLocal: true)
        collection.setDraggingSourceOperationMask(.copy, forLocal: false)
        collection.allowsMultipleSelection = false
        collection.allowsEmptySelection = true
        collection.register(PreviewGridItem.self, forItemWithIdentifier: PreviewGridItem.identifier)
        collection.setAccessibilityLabel(String(localized: "Icons", comment: "View mode: items as icons"))
        collection.onClose = { [weak self] in self?.onClose?() }
        collection.onActivate = { [weak self] in self?.activate() }
        collection.onContextMenu = { [weak self] in self?.menu(at: $0) }
        collection.onFocusChange = { [weak self] in self?.refreshSelectionState() }
        ThemeStyle.bind(collection, to: .content)
        scroll.documentView = collection
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        ThemeStyle.bind(scroll, to: .content)
        view = scroll
    }

    func apply(_ items: [PreviewItem], selected: PreviewItem?, resetScroll: Bool = false) {
        apply(.nodes(items), selection: selected.flatMap { chosen in items.firstIndex { $0 === chosen } }, resetScroll: resetScroll)
    }

    func apply(_ items: PreviewGridItems, selection: Int?, resetScroll: Bool = false) {
        guard !isClosed else { return }
        _ = view
        pause()
        isActive = true
        self.items = items
        applying = true
        layout.sections = [.init(group: nil, files: items.indices)]
        collection.reloadData()
        applying = false
        select(index: selection)
        if resetScroll { scroll.contentView.scroll(to: .zero); scroll.reflectScrolledClipView(scroll.contentView) }
    }

    func select(_ selected: PreviewItem?) {
        select(index: selected.flatMap { chosen in items.firstIndex { $0 === chosen } })
    }

    private func select(index: Int?) {
        guard !isClosed else { return }
        applying = true
        if let index, items.indices.contains(index) {
            collection.selectionIndexPaths = [IndexPath(item: index, section: 0)]
        } else { collection.selectionIndexPaths = [] }
        applying = false
        refreshSelectionState()
    }

    func updateAppearance() {
        layout.metrics = GridMetrics(iconSize: preferences.previewIconSize, typography: FileViewTypography(preferences: preferences))
        layout.invalidateLayout()
        for cell in collection.visibleItems().compactMap({ $0 as? PreviewGridItem }) {
            if let item = cell.item { configure(cell, item: item) }
        }
    }

    func pause() {
        presentation += 1
        isActive = false
        requests.cancelAll()
        archiveThumbnails?.cancelAll()
        collection.visibleItems().compactMap { $0 as? PreviewGridItem }.forEach { $0.stop() }
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        pause()
        onSelection = nil
        onActivate = nil
        onClose = nil
        onContextMenu = nil
        onDrag = nil
        requests.close()
        items = .nodes([])
        applying = true
        layout.sections = [.init(group: nil, files: items.indices)]
        collection.reloadData()
        applying = false
    }

    private func configure(_ cell: PreviewGridItem, item: PreviewItem) {
        guard isActive, !isClosed else { return }
        cell.configure(item, metrics: layout.metrics, preferences: preferences, thumbnails: thumbnails, requests: requests,
                       scale: view.window?.backingScaleFactor ?? 2, archiveRequests: archiveThumbnails)
    }

    var selectedIndex: Int? {
        collection.selectionIndexPaths.first.flatMap(items.index(at:))
    }

    private func activate() {
        guard isActive, !applying, let selectedIndex else { return }
        onActivate?(items[selectedIndex])
    }

    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int { section == 0 ? items.count : 0 }

    func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
        guard let index = items.index(at: indexPath) else { return NSCollectionViewItem() }
        let cell = collectionView.makeItem(withIdentifier: PreviewGridItem.identifier, for: indexPath)
        if let cell = cell as? PreviewGridItem { configure(cell, item: items[index]) }
        return cell
    }

    func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) { selectionChanged() }
    func collectionView(_ collectionView: NSCollectionView, didDeselectItemsAt indexPaths: Set<IndexPath>) { selectionChanged() }
    func collectionView(_ collectionView: NSCollectionView, pasteboardWriterForItemAt indexPath: IndexPath) -> NSPasteboardWriting? {
        guard !isClosed, isActive, let index = items.index(at: indexPath) else { return nil }
        return onDrag?(items[index])
    }

    /// Programmatic selection tells no delegate. Reporting it can replace the preview before the menu opens.
    private func menu(at path: IndexPath?) -> NSMenu? {
        guard isActive, !isClosed, !applying else { return nil }
        if let path {
            guard let index = items.index(at: path),
                  let cell = collection.item(at: path) as? PreviewGridItem, let item = cell.item,
                  items.matches(item, at: index) else { return nil }
        }
        let current = presentation
        let selection: Set<IndexPath> = path.map { [$0] } ?? []
        collection.selectionIndexPaths = selection
        selectionChanged()
        guard presentation == current, collection.selectionIndexPaths == selection else { return nil }
        return onContextMenu?()
    }

    private func selectionChanged() {
        guard !applying, isActive, !isClosed else { return }
        onSelection?(selectedIndex.map { items[$0] })
        refreshSelectionState()
    }

    private func refreshSelectionState() {
        for cell in collection.visibleItems().compactMap({ $0 as? PreviewGridItem }) { cell.updateState() }
    }

    func collectionView(_ collectionView: NSCollectionView, didEndDisplaying item: NSCollectionViewItem, forRepresentedObjectAt indexPath: IndexPath) {
        (item as? PreviewGridItem)?.stop()
    }
}

@MainActor final class PreviewCollectionView: NSCollectionView {
    var onClose: (() -> Void)?
    var onActivate: (() -> Void)?
    var onContextMenu: ((IndexPath?) -> NSMenu?)?
    var onFocusChange: (() -> Void)?

    isolated deinit { NotificationCenter.default.removeObserver(self) }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { noteFocusAfterChange() }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let accepted = super.resignFirstResponder()
        if accepted { noteFocusAfterChange() }
        return accepted
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        if let window {
            NotificationCenter.default.addObserver(self, selector: #selector(focusChanged), name: NSWindow.didBecomeKeyNotification, object: window)
            NotificationCenter.default.addObserver(self, selector: #selector(focusChanged), name: NSWindow.didResignKeyNotification, object: window)
        }
        onFocusChange?()
    }

    @objc private func focusChanged() { onFocusChange?() }

    private func noteFocusAfterChange() {
        DispatchQueue.main.async { [weak self] in self?.onFocusChange?() }
    }

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if event.keyCode == KeyCode.escape { onClose?() }
        else if event.keyCode == KeyCode.space, modifiers.isEmpty { if !event.isARepeat { onClose?() } }
        else if (event.keyCode == KeyCode.returnKey || event.keyCode == KeyCode.numpadEnter), modifiers.isEmpty { onActivate?() }
        else { super.keyDown(with: event) }
    }

    override func mouseDown(with event: NSEvent) {
        if handlesControlClick(event) { return }
        super.mouseDown(with: event)
        if event.clickCount == 2 { activate(at: convert(event.locationInWindow, from: nil)) }
    }

    /// A double click opens the item it is on. The collection view asks the cell, which is hit on its icon and name
    /// only (`GridItemView.hitTest`): beside them a click is on empty space, and opens none.
    func activate(at point: NSPoint) {
        if indexPathForItem(at: point) != nil { onActivate?() }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        menu(at: convert(event.locationInWindow, from: nil))
    }

    /// The menu for a right click at `point`: on an item that item is selected alone, and on empty space, the rest
    /// of a cell included, nothing stays selected.
    func menu(at point: NSPoint) -> NSMenu? {
        onContextMenu?(indexPathForItem(at: point))
    }
}
