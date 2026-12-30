import AppKit

/// What a file collection view's keys, focus and drags go to: its controller.
protocol FileCollectionHost: AnyObject {
    func handleKey(_ key: FileViewKey) -> Bool
    func focusChanged()
    func endDrop()
}

/// Icons' and Gallery's collection view: the file views' keys go to their controller, and focus, or the window
/// becoming key or not, redraws the selection's emphasis. Files are dragged out of it and dropped onto it; a drag out
/// of a read-only or server copy offers only what `FileDrop.sourceMask` allows. Each adds its own moves
/// (`move(for:plain:extend:)`), clicks and menus.
class FileCollectionView: NSCollectionView, FileViewDragSource {
    weak var host: (any FileCollectionHost)?
    let copies: CopyProviders
    private let keyboardFocus = FileKeyboardFocus()
    private var windowObservers: [NSObjectProtocol] = []

    init(copies: CopyProviders) {
        self.copies = copies
        super.init(frame: .zero)
        registerForDraggedTypes(FileDrop.types)
        setDraggingSourceOperationMask(FileDrop.sourceOperations(local: true), forLocal: true)
        setDraggingSourceOperationMask(FileDrop.sourceOperations(local: false), forLocal: false)
    }

    /// AppKit can read the old count for the first time as an insertion begins. Reload the first snapshot,
    /// then publish later files and their layout only inside the batch that inserts them.
    func applySnapshot(from previous: [FileEntry], to next: [FileEntry], incremental: Bool, install: () -> Void) {
        guard incremental, !previous.isEmpty,
              let inserted = FileInsertions.plan(from: previous, to: next), !inserted.isEmpty else {
            install()
            reloadData()
            return
        }
        let paths = Set(inserted.map { IndexPath(item: $0, section: 0) })
        performBatchUpdates {
            install()
            insertItems(at: paths)
        }
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        super.draggingExited(sender)
        host?.endDrop()
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        DragFacts.end(sender)
        // This destination callback is optional. NSView has no implementation to fall back to.
        if NSCollectionView.instancesRespond(to: #selector(NSDraggingDestination.draggingEnded(_:))) {
            super.draggingEnded(sender)
        }
        host?.endDrop()
    }

    override func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        FileDrop.sourceMask(super.draggingSession(session, sourceOperationMaskFor: context), session, copies: copies)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    var isEmphasized: Bool {
        guard let window else { return false }
        return window.isKeyWindow && window.firstResponder === self
    }

    /// Moves the selection for an arrow (without ⌘ or ⌃), Home or End: true when `keyCode` was one this view moves by.
    func move(for keyCode: UInt16, plain: Bool, extend: Bool) -> Bool { false }

    private var fileItems: (any FileItemCollection)? { host as? any FileItemCollection }

    private func keyboardKey(at index: Int) -> FilePathKey? {
        guard let fileItems, fileItems.entries.indices.contains(index) else { return nil }
        return fileItems.entries[index].fileViewKey
    }

    private func keyboardFrame(at index: Int) -> NSRect? {
        guard let path = fileItems?.keyboardPath(at: index) else { return nil }
        return layoutAttributesForItem(at: path)?.frame
    }

    override func layout() {
        super.layout()
        keyboardFocus.update(in: self, keyAt: keyboardKey, frameAt: keyboardFrame)
    }

    override func mouseDown(with event: NSEvent) {
        keyboardFocus.reset()
        super.mouseDown(with: event)
    }

    override func keyDown(with event: NSEvent) {
        guard let host else { return super.keyDown(with: event) }
        if let fileItems,
           keyboardFocus.handle(event, in: self, count: fileItems.entries.count,
                                selected: selectionIndexPaths.compactMap(fileItems.entryIndex).max(),
                                keyAt: keyboardKey, frameAt: keyboardFrame, toggle: fileItems.toggleKeyboardItem) { return }
        keyboardFocus.reset()
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if move(for: event.keyCode, plain: mods.isDisjoint(with: [.command, .control]), extend: mods.contains(.shift)) { return }
        if let key = FileViewKey.from(event) {
            if case .type = key {
                if host.handleKey(key) { return }
            } else {
                if !host.handleKey(key) { super.keyDown(with: event) }
                return
            }
        }
        super.keyDown(with: event)
    }

    override func becomeFirstResponder() -> Bool {
        let result = super.becomeFirstResponder()
        host?.focusChanged()
        return result
    }

    override func resignFirstResponder() -> Bool {
        let result = super.resignFirstResponder()
        if result { keyboardFocus.reset() }
        DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.host?.focusChanged() } }
        return result
    }

    isolated deinit { windowObservers.forEach(NotificationCenter.default.removeObserver) }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        windowObservers.forEach(NotificationCenter.default.removeObserver)
        windowObservers = []
        guard let window else { return }
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            windowObservers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.host?.focusChanged() }
            })
        }
    }
}

/// Tells a file view's delegate its selection: once after a run of changes made together, and only when it differs
/// from what was told last; or at once, when a menu is about to be built for it.
final class SelectionReports {
    private var pending: DispatchWorkItem?
    private var last: [URL] = []
    private weak var view: (any FileItemCollection)?

    init(_ view: any FileItemCollection) { self.view = view }

    func soon() {
        guard pending == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { _ = self?.report(force: false) }
        }
        pending = work
        DispatchQueue.main.async(execute: work)
    }

    func flush() {
        guard pending != nil else { return }
        report(force: false)
    }

    @discardableResult
    func now() -> [FileEntry] { report(force: true) }

    @discardableResult
    private func report(force: Bool) -> [FileEntry] {
        pending?.cancel()
        pending = nil
        guard let view else { return [] }
        let selection = view.selectedEntries
        let urls = selection.map(\.url)
        if force || urls != last {
            last = urls
            view.fileDelegate?.fileView(view, selectionDidChange: urls)
        }
        return selection
    }
}

/// Icons and Gallery: their items, found by URL, dragged out through their copy providers and dropped onto (a folder
/// springs open) or between, into the folder shown; and renaming one.
protocol FileItemCollection: FileCollectionController {
    var selectionReports: SelectionReports { get }
    var entries: [FileEntry] { get }
    var directory: URL? { get }
    var copies: CopyProviders { get }
    var springLoader: SpringLoader { get }
    var dropHighlight: DropHighlightView { get }
    func index(of url: URL) -> Int?
    func entryIndex(at path: IndexPath) -> Int?
    func keyboardPath(at index: Int) -> IndexPath?
    func toggleKeyboardItem(at index: Int)
    var backgroundDropPath: IndexPath { get }
}

extension FileItemCollection {
    func keyboardPath(at index: Int) -> IndexPath? {
        entries.indices.contains(index) ? IndexPath(item: index, section: 0) : nil
    }

    func flushPendingSelection() { selectionReports.flush() }

    /// Reporting the click can synchronously replace the selection, its folder or the delegate.
    func contextMenuForSelection(background: Bool) -> NSMenu? {
        guard let delegate = fileDelegate else { return nil }
        let folder = directory?.fileViewKey
        let selection = selectionReports.now()
        guard fileDelegate === delegate, directory?.fileViewKey == folder,
              selectedEntries == selection else { return nil }
        return delegate.contextMenu(for: self, background: background)
    }

    func entryIndex(at path: IndexPath) -> Int? {
        guard path.count == 2, path.section == 0, entries.indices.contains(path.item) else { return nil }
        return path.item
    }

    var backgroundDropPath: IndexPath { IndexPath(item: entries.count, section: 0) }

    func pasteboardWriter(at indexPath: IndexPath) -> NSPasteboardWriting? {
        guard let index = entryIndex(at: indexPath) else { return nil }
        return ContainerDragItem.writer(for: entries[index].url, copies: copies)
    }

    func validateDrop(_ info: NSDraggingInfo, proposedIndexPath: AutoreleasingUnsafeMutablePointer<NSIndexPath>,
                      dropOperation: UnsafeMutablePointer<NSCollectionView.DropOperation>) -> NSDragOperation {
        let urls = FileDrop.urls(info, copies: copies)
        let carriesFiles = !urls.isEmpty || FileDrop.promises(info, copies: copies)
        let proposed = proposedIndexPath.pointee as IndexPath
        guard entryIndex(at: proposed) != nil || proposed == backgroundDropPath else { endDrop(); return [] }
        let folder = dropFolder(at: proposed, operation: dropOperation.pointee)
        let resting = folder.flatMap { target in
            carriesFiles && !FileDrop.isInside(urls, target, during: info)
                && fileDelegate?.fileView(self, canSpringLoad: target, during: info) == true ? target : nil
        }
        springLoader.hover(resting, drag: info.draggingSequenceNumber)
        guard carriesFiles else { return hideDropHighlight() }
        if let folder {
            // A refusal belongs to this folder too. Falling through would move files to its parent.
            dropHighlight.isHidden = true
            return FileDrop.operation(urls, into: folder, info: info, copies: copies)
        }
        // Anywhere else drops into the folder being shown.
        guard directory != nil else { return hideDropHighlight() }
        proposedIndexPath.pointee = backgroundDropPath as NSIndexPath
        dropOperation.pointee = .before
        return dropIntoFolderShown(urls, info: info)
    }

    func dropIntoFolderShown(_ urls: [URL], info: NSDraggingInfo) -> NSDragOperation {
        guard !urls.isEmpty || FileDrop.promises(info, copies: copies), let directory else { return hideDropHighlight() }
        let operation = FileDrop.operation(urls, into: directory, info: info, copies: copies)
        dropHighlight.isHidden = operation.isEmpty
        return operation
    }

    func acceptDrop(_ info: NSDraggingInfo, indexPath: IndexPath, dropOperation: NSCollectionView.DropOperation) -> Bool {
        endDrop()
        let urls = FileDrop.urls(info, copies: copies)
        guard !urls.isEmpty || FileDrop.promises(info, copies: copies),
              entryIndex(at: indexPath) != nil || (dropOperation == .before && indexPath == backgroundDropPath) else { return false }
        let folder = dropFolder(at: indexPath, operation: dropOperation)
        return fileDelegate?.fileView(self, drop: urls, onto: folder, info: info) ?? false
    }

    private func dropFolder(at path: IndexPath, operation: NSCollectionView.DropOperation) -> URL? {
        guard operation == .on, let index = entryIndex(at: path), entries[index].isFolder else { return nil }
        return entries[index].url
    }

    /// The drag left or ended: nothing highlighted, and no folder waiting to spring open.
    func endDrop() {
        dropHighlight.isHidden = true
        springLoader.cancel()
    }

    @discardableResult
    func hideDropHighlight() -> NSDragOperation {
        dropHighlight.isHidden = true
        return []
    }

    /// The keyboard's lead once the selection is `selection`: it stays while it's selected, else it's the last item
    /// selected, so arrows never start from an item that isn't.
    static func lead(_ lead: Int?, keptIn selection: Set<IndexPath>, index: (IndexPath) -> Int? = { $0.item }) -> Int? {
        guard let lead else { return nil }
        let indexes = selection.compactMap(index)
        return indexes.contains(lead) ? lead : indexes.max()
    }

    /// Where renaming `url` starts: any rename under way cancelled, and the item, selected.
    func prepareRename(_ url: URL) -> (index: Int, entry: FileEntry)? {
        cancelRename()
        guard let index = index(of: url) else { return nil }
        restoreSelection([url], scroll: true)
        return (index, entries[index])
    }
}
