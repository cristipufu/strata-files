import AppKit
import Synchronization
import Testing
@testable import Strata
@testable import StrataAI
@testable import StrataConnections
@testable import StrataDev
@testable import StrataFiles
@testable import StrataQueue
@testable import StrataModel
@testable import StrataSearch

struct BrowserPresentationsTests {
    let testEnvironment: IndependentEnvironment

    init() throws { testEnvironment = try IndependentEnvironment() }

    private final class ReadLog {
        var folders: [URL] = []
        func record(_ folder: URL) { folders.append(folder) }
    }

    private func entries(_ tree: TestTree, _ paths: [String]) throws -> [FileEntry] {
        try paths.map { try #require(FileEntry(url: tree.url($0))) }
    }

    private func views<T: NSView>(_ view: NSView, of type: T.Type) -> [T] {
        (view as? T).map { [$0] } ?? view.subviews.flatMap { views($0, of: type) }
    }

    private var metadata: FileCollectionMetadata {
        FileCollectionMetadata(ordered: { $0.name < $1.name }, canMeasure: { _ in false }, size: { $0.size })
    }

    @Test func sharedContentPreservesEachNativeViewsSelectionPolicy() throws {
        let preferences = try Prefs.isolated()
        let tree = try TestTree("a.txt", "b.txt", "c.txt")
        let all = try entries(tree, ["b.txt", "a.txt", "c.txt"])
        var sizes = 0, permissions = 0, comparisons = 0
        let metadata = FileCollectionMetadata(ordered: { comparisons += 1; return $0.name < $1.name },
                                              canMeasure: { _ in permissions += 1; return false },
                                              size: { sizes += 1; return $0.size })
        let controllers: [FileCollectionController] = [GridViewController(preferences: preferences, thumbnails: testEnvironment.services.thumbnails, itemInfo: testEnvironment.services.itemInfo, copies: testEnvironment.services.copies, clipboard: testEnvironment.services.clipboard, statuses: try .isolated()),
                                                       ColumnBrowserViewController(directoryReader: testEnvironment.services.directories, preferences: preferences, thumbnails: testEnvironment.services.thumbnails, itemInfo: testEnvironment.services.itemInfo, copies: testEnvironment.services.copies, clipboard: testEnvironment.services.clipboard, statuses: try .isolated(), names: FolderNames(read: FolderNames.read)),
                                                       GalleryViewController(thumbnails: testEnvironment.services.thumbnails, copies: testEnvironment.services.copies, clipboard: testEnvironment.services.clipboard, statuses: try .isolated()), TreemapViewController(copies: testEnvironment.services.copies)]
        for controller in controllers {
            sizes = 0; permissions = 0; comparisons = 0
            controller.view.frame = NSRect(x: 0, y: 0, width: 1000, height: 700)
            controller.apply(FileCollectionContent(directory: tree.root, entries: Array(all.prefix(2)), matches: [:]),
                             metadata: metadata, animated: false)
            controller.select([all[1].url], scroll: false)
            controller.apply(FileCollectionContent(directory: tree.root, entries: all, matches: [:]),
                             metadata: metadata, animated: false)
            #expect(controller.selectedURLs == [all[1].url])
            #expect(comparisons == 0 && permissions == 0)
            #expect(sizes == (controller is TreemapViewController ? 5 : 0))

            controller.apply(FileCollectionContent(directory: tree.root, entries: [all[0], all[2]], matches: [:]),
                             metadata: metadata, animated: false)
            #expect(controller.selectedURLs == (controller is GalleryViewController ? [all[0].url] : []))
            controller.apply(FileCollectionContent(directory: tree.root, entries: [], matches: [:]),
                             metadata: metadata, animated: false)
            #expect(controller.selectedEntries.isEmpty)
        }
        #expect(tree.snapshot() == ["a.txt", "b.txt", "c.txt"])
    }

    @Test(arguments: [BrowserViewMode.grid, .gallery])
    func aReloadSeparatesTwoUserSelectionsWithoutReportingItsOwnAsAClick(_ mode: BrowserViewMode) async throws {
        let tree = try TestTree("a", "b", "c")
        let items = try entries(tree, ["a", "b", "c"])
        let fixture = try await BrowserSelectionFixture(tree.root)
        defer { fixture.windows.detach() }
        let browser = fixture.browser
        browser.setMode(mode, remember: false)
        browser.apply(items, preservingState: true)
        let initial = browser.selectionRevision

        browser.select([items[2].url])
        browser.apply(Array(items.prefix(2)), preservingState: true)
        #expect(browser.selectionRevision == initial + 1)
        #expect(browser.selectedURLs == (mode == .gallery ? [items[0].url] : []))
        await withCheckedContinuation { turn in DispatchQueue.main.async { turn.resume() } }
        #expect(browser.selectionRevision == initial + 1)

        browser.select([items[1].url])
        await withCheckedContinuation { turn in DispatchQueue.main.async { turn.resume() } }
        #expect(browser.selectionRevision == initial + 2)
        #expect(browser.selectedURLs == [items[1].url])
    }

    @Test(arguments: [BrowserViewMode.list, .grid, .columns, .gallery, .treemap])
    func optionArrowsSelectSeparatedFiles(_ mode: BrowserViewMode) async throws {
        let names = (1...7).map { "\($0).txt" }
        let tree = try TestTree(names)
        for name in names { try Data(name.utf8).write(to: tree.url(name)) }
        let items = try entries(tree, names)
        let fixture = try await BrowserSelectionFixture(tree.root)
        defer { fixture.windows.detach() }
        let browser = fixture.browser
        browser.setMode(mode, remember: false)
        browser.apply(items, preservingState: true)
        browser.view.layoutSubtreeIfNeeded()

        let fileView = browser.focusView
        let expected = [items[1], items[3], items[6]].map(\.url)
        browser.select([items[0].url])

        func press(_ code: UInt16, repeat repeats: Bool = false) throws {
            let characters: String = switch code {
            case KeyCode.rightArrow: "\u{F703}"
            case KeyCode.upArrow: "\u{F700}"
            default: "\u{F701}"
            }
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .option,
                timestamp: 0, windowNumber: fileView.window?.windowNumber ?? 0, context: nil,
                characters: characters, charactersIgnoringModifiers: characters, isARepeat: repeats, keyCode: code))
            fileView.keyDown(with: event)
        }

        try press(KeyCode.rightArrow)
        #expect(browser.selectedURLs.isEmpty)
        try press(KeyCode.downArrow)
        try press(KeyCode.rightArrow)
        for _ in 0..<2 { try press(KeyCode.downArrow) }
        #expect(browser.selectedURLs == [expected[0]])
        try press(KeyCode.rightArrow)
        for _ in 0..<3 { try press(KeyCode.downArrow) }
        try press(KeyCode.rightArrow)
        try press(KeyCode.rightArrow, repeat: true)
        #expect(Set(browser.selectedURLs) == Set(expected))
        try press(KeyCode.rightArrow)
        #expect(Set(browser.selectedURLs) == Set(expected.prefix(2)))
        for _ in 0..<3 { try press(KeyCode.upArrow) }
        try press(KeyCode.rightArrow)
        for _ in 0..<2 { try press(KeyCode.upArrow) }
        try press(KeyCode.rightArrow)
        #expect(browser.selectedURLs.isEmpty)

        if mode == .gallery {
            browser.apply(items, preservingState: true)
            #expect(browser.selectedURLs.isEmpty)
        }
        if mode == .list {
            browser.applySort(.name, ascending: false)
            try press(KeyCode.rightArrow)
            #expect(browser.selectedURLs.isEmpty)
        }
    }

    @Test func iconsAndGalleryTakeFileDrags() throws {
        let preferences = try Prefs.isolated()
        let controllers: [NSViewController] = [
            GridViewController(preferences: preferences, thumbnails: testEnvironment.services.thumbnails, itemInfo: testEnvironment.services.itemInfo, copies: testEnvironment.services.copies, clipboard: testEnvironment.services.clipboard, statuses: try .isolated()),
            GalleryViewController(thumbnails: testEnvironment.services.thumbnails, copies: testEnvironment.services.copies, clipboard: testEnvironment.services.clipboard, statuses: try .isolated())]
        for controller in controllers {
            let collection = try #require(views(controller.view, of: FileCollectionView.self).first)
            #expect(Set(FileDrop.types).isSubset(of: collection.registeredDraggedTypes), "\(controller)")
        }
    }

    /// Icons and Gallery decide a drop alike: onto the folder it rests on (never a dragged one), a move on one disk
    /// unless Option is held, anywhere else into the folder shown.
    @Test func iconsAndGalleryDecideWhereADropGoesAndWhetherItMoves() async throws {
        let preferences = try Prefs.isolated()
        let tree = try TestTree("shown/inner/inside.txt", "a.txt")
        let inner = try #require(FileEntry(url: tree.url("shown/inner")))
        let controllers: [any FileItemCollection] = [
            GridViewController(preferences: preferences, thumbnails: testEnvironment.services.thumbnails, itemInfo: testEnvironment.services.itemInfo, copies: testEnvironment.services.copies, clipboard: testEnvironment.services.clipboard, statuses: try .isolated()),
            GalleryViewController(thumbnails: testEnvironment.services.thumbnails, copies: testEnvironment.services.copies, clipboard: testEnvironment.services.clipboard, statuses: try .isolated())]
        for controller in controllers {
            controller.view.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
            controller.apply(FileCollectionContent(directory: tree.url("shown"), entries: [inner], matches: [:]),
                             metadata: metadata, animated: false)
            // Asked once, then again once what the disk says about the drag has been read.
            func decide(_ drag: FileDrag) async -> (operation: NSDragOperation, item: Int, on: Bool) {
                var proposed = IndexPath(item: 0, section: 0) as NSIndexPath
                var dropOperation = NSCollectionView.DropOperation.on
                _ = controller.validateDrop(drag, proposedIndexPath: &proposed, dropOperation: &dropOperation)
                await DragFacts.of(drag).settled()
                proposed = IndexPath(item: 0, section: 0) as NSIndexPath
                dropOperation = .on
                let operation = controller.validateDrop(drag, proposedIndexPath: &proposed, dropOperation: &dropOperation)
                return (operation, (proposed as IndexPath).item, dropOperation == .on)
            }
            let offered: NSDragOperation = [.copy, .move, .generic]
            let moved = await decide(FileDrag([tree.url("a.txt")], offering: offered))
            #expect(moved.operation == .move && moved.item == 0 && moved.on, "\(controller)")
            let copied = await decide(FileDrag([tree.url("a.txt")], offering: offered, modifiers: .option))
            #expect(copied.operation == .copy && copied.item == 0 && copied.on, "\(controller)")
            let back = FileDrag([tree.url("shown/inner/inside.txt")], from: OfferingSource(offered), modifiers: .command)
            let refused = await decide(back)
            #expect(refused.operation.isEmpty && refused.item == 0 && refused.on && controller.dropHighlight.isHidden)
            // Refusing a drop onto the dragged folder itself must also leave the background alone.
            let itself = await decide(FileDrag([tree.url("shown/inner")], offering: offered))
            #expect(itself.operation == [] && itself.item == 0 && itself.on && controller.dropHighlight.isHidden, "\(controller)")
            let nothing = await decide(FileDrag([], offering: offered))
            #expect(nothing.operation == [] && nothing.item == 0 && nothing.on && controller.dropHighlight.isHidden, "\(controller)")
        }
        #expect(tree.snapshot() == ["a.txt", "shown/", "shown/inner/", "shown/inner/inside.txt"])
    }

    /// Icons and Gallery keep the keyboard's lead on a selected item, so arrows never start from one that isn't.
    @Test func theKeyboardsLeadStaysOnASelectedItem() {
        func indexes(_ items: [Int]) -> Set<IndexPath> { Set(items.map { IndexPath(item: $0, section: 0) }) }
        #expect(GridViewController.lead(2, keptIn: indexes([0, 2])) == 2)
        #expect(GridViewController.lead(2, keptIn: indexes([0, 1, 4])) == 4)
        #expect(GalleryViewController.lead(3, keptIn: indexes([1])) == 1)
        #expect(GalleryViewController.lead(3, keptIn: []) == nil)
        #expect(GridViewController.lead(nil, keptIn: indexes([1])) == nil)
    }

    @Test func directoryContextChangesEvenWhenTheNewFolderIsEmpty() throws {
        let preferences = try Prefs.isolated()
        let tree = try TestTree("old/a.txt", "new/")
        let old = FileCollectionContent(directory: tree.url("old"), entries: try entries(tree, ["old/a.txt"]), matches: [:])
        let empty = FileCollectionContent(directory: tree.url("new"), entries: [], matches: [:])
        let grid = GridViewController(preferences: preferences, thumbnails: testEnvironment.services.thumbnails, itemInfo: testEnvironment.services.itemInfo, copies: testEnvironment.services.copies, clipboard: testEnvironment.services.clipboard, statuses: try .isolated())
        let columns = ColumnBrowserViewController(directoryReader: testEnvironment.services.directories, preferences: preferences, thumbnails: testEnvironment.services.thumbnails, itemInfo: testEnvironment.services.itemInfo, copies: testEnvironment.services.copies, clipboard: testEnvironment.services.clipboard, statuses: try .isolated(), names: FolderNames(read: FolderNames.read))
        let gallery = GalleryViewController(thumbnails: testEnvironment.services.thumbnails, copies: testEnvironment.services.copies, clipboard: testEnvironment.services.clipboard, statuses: try .isolated())
        for controller in [grid, columns, gallery] as [FileCollectionController] {
            controller.apply(old, metadata: metadata, animated: false)
            controller.apply(empty, metadata: metadata, animated: false)
            #expect(controller.selectedEntries.isEmpty)
        }
        #expect(grid.directory == empty.directory)
        #expect(columns.root == empty.directory && columns.activeDirectory == empty.directory)
        #expect(gallery.directory == empty.directory)
        #expect(tree.snapshot() == ["new/", "old/", "old/a.txt"])
    }

    @Test func deeperColumnsUseTheLiveComparatorAndKeepTheirOwnSelectionOnRootRefresh() async throws {
        let preferences = try Prefs.isolated()
        let tree = try TestTree("folder/a.txt", "folder/z.txt", "other.txt")
        let root = try entries(tree, ["folder", "other.txt"]), children = try entries(tree, ["folder/a.txt", "folder/z.txt"])
        let reads = ReadLog()
        let reader = DirectoryReader { folder, _, _ in await reads.record(folder); return children }
        let columns = ColumnBrowserViewController(directoryReader: reader, preferences: preferences, thumbnails: testEnvironment.services.thumbnails, itemInfo: testEnvironment.services.itemInfo, copies: testEnvironment.services.copies, clipboard: testEnvironment.services.clipboard, statuses: try .isolated(), names: FolderNames(read: FolderNames.read))
        columns.view.frame = NSRect(x: 0, y: 0, width: 1000, height: 700)
        let content = FileCollectionContent(directory: tree.root, entries: root, matches: [:])
        let descending = Mutex(false)
        var comparisons = 0
        let metadata = FileCollectionMetadata(ordered: { a, b in
            comparisons += 1
            return descending.withLock { $0 } ? a.name > b.name : a.name < b.name
        }, canMeasure: { _ in false }, size: { _ in nil })
        columns.apply(content, metadata: metadata, animated: false)
        descending.withLock { $0 = true }
        columns.select([root[0].url], scroll: false)
        let pane = try #require(views(columns.view, of: ColumnPane.self).first { $0.folder.fileViewKey == root[0].url.fileViewKey })
        await pane.directoryReads.task?.value
        #expect(reads.folders == [root[0].url] && comparisons > 0)
        #expect(pane.entries.map(\.name) == ["z.txt", "a.txt"])
        pane.select([children[0].url], scroll: false)
        #expect(columns.selectedURLs == [children[0].url])
        columns.apply(content, metadata: metadata, animated: false)
        #expect(columns.selectedURLs == [children[0].url])
        #expect(views(columns.view, of: ColumnPane.self).contains { $0 === pane })
        #expect(tree.snapshot() == ["folder/", "folder/a.txt", "folder/z.txt", "other.txt"])
    }

    @Test func columnContentPassesMatchHighlightsIntoNativeText() throws {
        let preferences = try Prefs.isolated()
        let tree = try TestTree("alpha.txt")
        let entry = try #require(FileEntry(url: tree.url("alpha.txt")))
        let columns = ColumnBrowserViewController(directoryReader: testEnvironment.services.directories, preferences: preferences, thumbnails: testEnvironment.services.thumbnails, itemInfo: testEnvironment.services.itemInfo, copies: testEnvironment.services.copies, clipboard: testEnvironment.services.clipboard, statuses: try .isolated(), names: FolderNames(read: FolderNames.read))
        columns.apply(FileCollectionContent(directory: tree.root, entries: [entry], matches: [entry.url: [0, 1]]),
                      metadata: metadata, animated: false)
        let pane = try #require(views(columns.view, of: ColumnPane.self).first)
        let cell = try #require(pane.tableView(pane.tableView, viewFor: pane.tableView.tableColumns.first, row: 0) as? NSTableCellView)
        let text = try #require(cell.textField?.attributedStringValue)
        #expect(text.string == entry.name)
        let highlighted = try #require(text.attribute(.font, at: 0, effectiveRange: nil) as? NSFont)
        let normal = try #require(text.attribute(.font, at: 3, effectiveRange: nil) as? NSFont)
        #expect(highlighted != normal)
        #expect(tree.snapshot() == ["alpha.txt"])
    }

    @Test func diskUsageUsesMeasurementsOnlyForItsOwnContentsAndKeepsUnknownTotals() throws {
        func entry(_ name: String, folder: Bool = true, link: Bool = false, volume: Bool = false) -> FileEntry {
            FileEntry(url: URL(fileURLWithPath: "/strata-presentations-fixture/" + name), name: name,
                      isDirectory: folder, isPackage: false, isHidden: false, isSymlink: link, isVolume: volume,
                      size: 7, modified: nil, created: nil, added: nil, kind: "", contentType: nil)
        }
        let all = [entry("known"), entry("pending"), entry("guarded"), entry("link", link: true),
                   entry("disk", volume: true), entry("file", folder: false)]
        var permissionReads: [String] = [], sizeReads: [String] = []
        let sizes: [String: Int64] = ["known": 42, "guarded": 0, "link": 0, "disk": 0, "file": 7]
        let metadata = FileCollectionMetadata(ordered: { $0.name < $1.name }, canMeasure: {
            permissionReads.append($0.name)
            return $0.name != "guarded"
        }, size: { sizeReads.append($0.name); return sizes[$0.name] })
        let map = TreemapViewController(copies: testEnvironment.services.copies)
        map.apply(FileCollectionContent(directory: all[0].url.deletingLastPathComponent(), entries: all, matches: [:]),
                  metadata: metadata, animated: false)
        #expect(permissionReads == ["known", "pending", "guarded"])
        #expect(sizeReads == all.map(\.name))
        #expect(map.unmeasured == 1)
        #expect(map.items.map(\.bytes) == [42, nil, 0, 0, 0, 7])
        map.select([all[0].url], scroll: false)
        #expect(map.selectedEntries == [all[0]])
    }

    @Test func presentationsAreLazyReusedAndAttachedOnlyToTheirOwnBrowser() throws {
        let first = BrowserViewController(services: testEnvironment.services), second = BrowserViewController(services: testEnvironment.services)
        first.setStoredMode(.list); second.setStoredMode(.list)
        _ = first.view; _ = second.view
        #expect(first.presentations.cached.isEmpty && second.presentations.cached.isEmpty)
        var identities: [BrowserViewMode: ObjectIdentifier] = [:]
        for _ in 0..<3 {
            for mode in BrowserViewMode.ordered {
                first.setMode(mode, remember: false)
                second.setMode(mode, remember: false)
                if mode == .list {
                    #expect(!first.outlineScrollView.isHidden)
                    #expect(first.presentations.cached.allSatisfy { $0.view.superview == nil })
                    continue
                }
                let active = try #require(first.activeView)
                if let identity = identities[mode] { #expect(ObjectIdentifier(active) == identity) }
                identities[mode] = ObjectIdentifier(active)
                #expect(active !== second.activeView)
                #expect(active.parent === first && active.view.superview === first.view)
                #expect(active.fileDelegate === first)
                #expect(first.presentations.cached.filter { $0.view.superview != nil }.count == 1)
                #expect(first.view.constraints.filter { ($0.firstItem as? NSView) === active.view }.count == 4)
                #expect(active.insetsContentToSafeArea == (mode == .columns))
            }
        }
        #expect(first.presentations.cached.count == 4 && second.presentations.cached.count == 4)
        first.showMessage(symbol: "magnifyingglass", title: "Waiting")
        #expect(first.activeView == nil && !first.outlineScrollView.isHidden)
        #expect(first.presentations.cached.allSatisfy { $0.view.superview == nil })
        #expect(second.activeView != nil)
    }

    @Test func cachedPresentationsAndTheirMetadataDoNotRetainTheBrowser() async throws {
        let tree = try TestTree("a.txt", "b.txt")
        let entries = try entries(tree, ["a.txt", "b.txt"])
        let reader = DirectoryReader { _, _, _ in entries }
        var browser: BrowserViewController? = BrowserViewController(services: BrowserServices.configured(
            transfers: testEnvironment.services.transfers,
            visits: testEnvironment.services.visits,
            windows: .headless,
            remote: testEnvironment.services.remote,
            containers: testEnvironment.services.containers,
            containerStore: testEnvironment.services.containerStore,
            clipboard: testEnvironment.services.clipboard,
            directories: reader))
        weak let owner = browser
        browser?.setStoredMode(.list)
        _ = browser?.view
        browser?.load(tree.root)
        await browser?.directoryReads.task?.value
        for mode in BrowserViewMode.ordered { browser?.setMode(mode, remember: false) }
        let presentations = try #require(browser?.presentations)
        #expect(presentations.cached.count == 4)
        browser = nil
        let deadline = ContinuousClock.now + .seconds(10)
        while owner != nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(owner == nil)
        #expect(presentations.cached.allSatisfy { $0.fileDelegate == nil })
        #expect(presentations.columnController?.sortComparator(entries[0], entries[1]) == true)
        presentations.columnController?.onLocationChange?(tree.root)
        presentations.treemapController?.onDrill?(tree.root)
        #expect(tree.snapshot() == ["a.txt", "b.txt"])
    }
}
