import AppKit
import ApplicationServices
import Synchronization
import UniformTypeIdentifiers
import StrataSupport

/// Settings ▸ General ▸ Search box in the Dock (off unless you turn it on). Apple's Dock takes no plug-ins, so Strata
/// keeps a gap of empty spacer tiles in it (see `DockGapTiles`), right after its own icon, and floats its own search box
/// over them, shaped like the icons around it. It finds what ⌘K finds (see `DockSearchItems`), plus apps, plain English
/// and documents by their content; results rise above it in ⌘K's rows. Where the Dock draws the gap is read through
/// Accessibility, which the box needs to find its place.
final class DockSearch: NSObject {
    static let shared = DockSearch(notifications: .default, readTiles: DockGapTiles.read,
                                   writeTiles: DockGapTiles.write, restartDock: DockGapTiles.restartDock,
                                   makePanels: DockSearchPanels.connected)

    private let readTiles: () -> [[String: Any]]?
    private let writeTiles: ([[String: Any]]) -> Void
    private let restartDock: () -> Void
    private let makePanels: @MainActor (String) -> DockSearchPanels
    private var panels: DockSearchPanels?

    init(notifications: NotificationCenter, readTiles: @escaping () -> [[String: Any]]?,
         writeTiles: @escaping ([[String: Any]]) -> Void, restartDock: @escaping () -> Void,
         makePanels: @escaping @MainActor (String) -> DockSearchPanels) {
        self.readTiles = readTiles
        self.writeTiles = writeTiles
        self.restartDock = restartDock
        self.makePanels = makePanels
        super.init()
        notifications.addObserver(self, selector: #selector(disable), name: NSApplication.willTerminateNotification, object: nil)
    }

    isolated deinit { panels?.close() }

    /// AppKit can deliver events even to hidden panels. Only an enabled search owns panels or an Accessibility reader.
    func apply(enabled: Bool) {
        guard enabled else {
            if panels != nil { disable() }
            return
        }
        guard panels == nil else { return }
        let bundleID = Bundle.main.bundleIdentifier ?? "dev.strata.app"
        panels = makePanels(bundleID)
        updateTiles { DockGapTiles.adding(to: $0, after: bundleID) }
        panels?.start()
    }

    /// Quitting also cleans up a gap left by an earlier run, without creating a search or changing the preference.
    @objc private func disable() {
        let previous = panels
        panels = nil
        previous?.close()
        updateTiles(DockGapTiles.removing)
    }

    private func updateTiles(_ change: ([[String: Any]]) -> [[String: Any]]) {
        guard let apps = readTiles() else { return }
        let changed = change(apps)
        guard changed.count != apps.count else { return }
        writeTiles(changed)
        restartDock()
    }
}

/// The search field, results and pending reads live together until search is turned off.
final class DockSearchPanels: NSObject, NSTextFieldDelegate, NSTableViewDataSource, NSTableViewDelegate {
    typealias ReadLayout = @MainActor (@escaping @MainActor (DockLayout?) -> Void) -> Void

    static func connected(to bundleID: String) -> DockSearchPanels {
        // The box can't be placed without reading the Dock. macOS asks once for Accessibility access.
        if !AXIsProcessTrusted() {
            // kAXTrustedCheckOptionPrompt's value, spelled out (the global isn't concurrency-safe).
            _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        }
        DockSearchItems.readApps()
        let reader = DockReader()
        return DockSearchPanels { reader.layout(anchor: bundleID, then: $0) }
    }

    private let box = DockSearchPanel(contentRect: NSRect(x: 0, y: 0, width: 200, height: 38),
                                      styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    private let results = DockSearchPanel(contentRect: NSRect(x: 0, y: 0, width: 560, height: 100),
                                          styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    private let field = NSTextField()
    private let table = PressedRowTable()
    private let boxGlass = NSGlassEffectView()
    private let ranker = PaletteRanker()
    private var follower: Timer?
    private let readLayout: ReadLayout
    private var placed: NSRect?
    private var pendingRank: DispatchWorkItem?
    /// Rows the card has room for: it grows as results come in but doesn't shrink while you type (no jumping).
    private var cardRows = 0
    /// What the table shows, to leave it alone when an update brings the same rows.
    private var shownRows: [String] = []

    private static let rowHeight: CGFloat = 46
    private static let maxVisibleRows = 8
    private static let resultsWidth: CGFloat = 560

    init(readLayout: @escaping ReadLayout) {
        self.readLayout = readLayout
        super.init()
        build()
        ranker.lateItems = { query in
            async let found = DockSearchItems.lateItems(query)
            let rows = await PaletteItem.lookupRows(for: query, in: BrowserServices.shared.places) { url, _ in
                DockSearchItems.show(url)
            }
            return rows + (await found)
        }
        ranker.goToPath = { url in DockSearchItems.show(url) }
        ranker.emptyResults = { source in
            let workspaces: [PaletteItem] = Array(source.filter { $0.kind == .workspace }.prefix(3))
            let folders: [PaletteItem] = Array(source.filter { $0.kind == .folder }.prefix(6))
            return workspaces + folders
        }
        ranker.lateArrived = { [weak self] keeping in self?.showResults(keeping: keeping) }
        // Index and documents only once typing pauses; names (folders, apps, commands) as you type.
        ranker.lateDelay = .milliseconds(180)
        ranker.selectedIdentity = { [weak self] in
            guard let self, ranker.results.indices.contains(table.selectedRow) else { return nil }
            return ranker.results[table.selectedRow].item.id
        }
    }

    func start() {
        guard follower == nil else { return }
        follower = Timer.scheduledTimer(withTimeInterval: 0.12, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.follow() }
        }
        follow()
    }

    func close() {
        follower?.invalidate()
        follower = nil
        placed = nil
        clear()
        results.close()
        box.close()
    }

    // MARK: - Keeping the box over the gap

    /// Puts the box over the gap, sized and rounded like the icons beside it; hides it while the gap isn't shown (the
    /// Dock hidden, on the left or right, or not open to Accessibility yet).
    private func follow() {
        readLayout { [weak self] layout in self?.place(at: layout) }
    }

    /// Not once it's been turned off meanwhile.
    private func place(at layout: DockLayout?) {
        guard follower != nil else { return }
        guard let layout else {
            if placed != nil {
                placed = nil
                clear()
                box.orderOut(nil)
            }
            return
        }
        let frame = layout.boxFrame
        guard frame != placed else { return }
        placed = frame
        box.setFrame(frame, display: true)
        boxGlass.cornerRadius = layout.cornerRadius
        field.font = .systemFont(ofSize: max(12, min(15, frame.height * 0.37)))
        box.orderFrontRegardless()
        placeResults()
    }

    private func placeResults() {
        let typing = !field.stringValue.trimmingCharacters(in: .whitespaces).isEmpty
        // While you type, the card stays up even between results (the slow ones still coming).
        guard let placed, box.isKeyWindow || results.isKeyWindow,
              !ranker.results.isEmpty || (typing && ranker.isSearching && cardRows > 0) else {
            results.orderOut(nil)
            cardRows = 0
            return
        }
        let count = min(ranker.results.count, Self.maxVisibleRows)
        cardRows = typing ? max(cardRows, count) : count
        let margin = ShadowedGlass.margin
        let rows = CGFloat(max(cardRows, 1))
        let width = Self.resultsWidth + margin * 2
        let height = rows * Self.rowHeight + 12 + margin * 2
        let screen = NSScreen.screens.first { $0.frame.intersects(placed) } ?? NSScreen.main
        let visible = screen?.visibleFrame ?? placed
        // The card's glass starts at the box's left edge, 10 points above it; it stays on screen.
        let x = min(max(placed.minX - margin, visible.minX - margin + 8), visible.maxX + margin - 8 - width)
        let frame = NSRect(x: x, y: placed.maxY + 10 - margin, width: width, height: height)
        if results.frame != frame { results.setFrame(frame, display: true) }
        table.tableColumns.first?.width = Self.resultsWidth - 8
        if !results.isVisible { results.orderFrontRegardless() }
    }

    // MARK: - Searching

    @objc private func boxBecameKey() {
        // What there is to find changes between visits (folders used, workspaces saved, apps installed).
        ranker.source = DockSearchItems.items()
        ranker.rank(field.stringValue)
        showResults()
    }

    func controlTextDidChange(_ obj: Notification) {
        // Keystrokes in quick succession rank once, after the last of them.
        pendingRank?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.pendingRank = nil
                self.ranker.rank(self.field.stringValue)
                self.showResults()
            }
        }
        pendingRank = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(50), execute: work)
    }

    private func showResults(keeping selectedID: PaletteItem.ID? = nil) {
        let rows = ranker.results
        let keys = rows.map { "\($0.item.title)\u{1}\($0.item.subtitle)\u{1}\($0.matches)" }
        // The same rows again (a keystroke that changed nothing shown): no redraw.
        if keys != shownRows {
            shownRows = keys
            table.reloadData()
        }
        let keep = selectedID.flatMap { id in rows.firstIndex { $0.item.id == id } } ?? 0
        if !rows.isEmpty, table.selectedRow != keep {
            table.selectRowIndexes([keep], byExtendingSelection: false)
        }
        placeResults()
        results.contentView?.layoutSubtreeIfNeeded()
        ChoiceList.reveal(keep, in: table)
    }

    private func clear() {
        pendingRank?.cancel()
        pendingRank = nil
        field.stringValue = ""
        ranker.cancel()
        shownRows = []
        table.reloadData()
        cardRows = 0
        results.orderOut(nil)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.moveDown(_:)):
            moveSelection(1)
        case #selector(NSResponder.moveUp(_:)):
            moveSelection(-1)
        case #selector(NSResponder.insertNewline(_:)):
            // ⌘Return shows the item in Strata instead of opening it. A typed path still being looked up goes once found.
            finishTyping()
            let reveal = NSApp.currentEvent?.modifierFlags.contains(.command) == true
            ranker.afterPathLookup { [weak self] in
                guard let self else { return }
                run(table.selectedRow, reveal: reveal)
            }
        case #selector(NSResponder.cancelOperation(_:)):
            if field.stringValue.isEmpty { box.resignKey() }
            clear()
        default:
            return false
        }
        return true
    }

    /// Return and the arrows act on what was typed, not on the results from a keystroke before.
    private func finishTyping() {
        guard let pending = pendingRank else { return }
        pending.cancel()
        pendingRank = nil
        ranker.rank(field.stringValue)
        showResults()
    }

    private func moveSelection(_ delta: Int) {
        finishTyping()
        let rows = ranker.results.count
        guard rows > 0 else { return }
        ranker.rowChosen = true
        let row = max(0, min(rows - 1, table.selectedRow + delta))
        table.selectRowIndexes([row], byExtendingSelection: false)
        table.scrollRowToVisible(row)
    }

    @objc private func clickedRow() {
        let activation = table.activation
        guard activation != .movedAway,
              let item = ranker.clickedItem(table.clickedRow, byMouse: activation == .click) else { return }
        run(item, reveal: NSApp.currentEvent?.modifierFlags.contains(.command) == true)
    }

    private func run(_ row: Int, reveal: Bool) {
        guard ranker.results.indices.contains(row) else { return }
        let item = ranker.results[row].item
        run(item, reveal: reveal)
    }

    private func run(_ item: PaletteItem, reveal: Bool) {
        clear()
        box.resignKey()
        if reveal, let url = item.url {
            (NSApp.delegate as? AppDelegate)?.revealInStrata([url])
        } else {
            item.run()
        }
    }

    @objc private func focusLeft() {
        // Results stay while one is being clicked; anywhere else closes them.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.box.isKeyWindow, !self.results.isKeyWindow else { return }
                // A Return still waiting for a typed path, or a click, doesn't run once you've moved on.
                self.ranker.dropPending()
                self.results.orderOut(nil)
            }
        }
    }

    // MARK: - Results table (⌘K's rows)

    func numberOfRows(in tableView: NSTableView) -> Int { ranker.results.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard ranker.results.indices.contains(row) else { return nil }
        let id = NSUserInterfaceItemIdentifier("PaletteCell")
        let cell = tableView.makeView(withIdentifier: id, owner: nil) as? PaletteCell ?? {
            let cell = PaletteCell()
            cell.identifier = id
            return cell
        }()
        let result = ranker.results[row]
        cell.configure(result.item, matches: result.matches)
        cell.isRowSelected = row == tableView.selectedRow
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        let selected = table.selectedRow
        table.enumerateAvailableRowViews { rowView, row in
            (rowView.existingCell(at: 0) as? PaletteCell)?.isRowSelected = row == selected
        }
    }

    // MARK: - Views

    private func build() {
        setUpPanels()
        boxGlass.cornerRadius = 9
        boxGlass.contentView = searchRow()
        box.contentView = boxGlass
        setUpResults()
        NotificationCenter.default.addObserver(self, selector: #selector(boxBecameKey), name: NSWindow.didBecomeKeyNotification, object: box)
        NotificationCenter.default.addObserver(self, selector: #selector(focusLeft), name: NSWindow.didResignKeyNotification, object: box)
        NotificationCenter.default.addObserver(self, selector: #selector(focusLeft), name: NSWindow.didResignKeyNotification, object: results)
    }

    /// The box and its results float just above the Dock, on every Space, without a window shadow.
    private func setUpPanels() {
        let aboveDock = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)) + 1)
        for panel in [box, results] {
            panel.isOpaque = false
            panel.backgroundColor = .clear
            // Neither has a window shadow: the Dock's icons cast none, and on a focused panel it's a dark ring that
            // doesn't follow the glass. The results card's glass draws its own (`ShadowedGlass`).
            panel.hasShadow = false
            panel.level = aboveDock
            panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
            panel.hidesOnDeactivate = false
            panel.isMovable = false
            panel.isExcludedFromWindowsMenu = true
            panel.isReleasedWhenClosed = false
        }
    }

    /// A magnifier and the field typed in.
    private func searchRow() -> NSView {
        let magnifier = NSImageView(image: NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil) ?? NSImage())
        magnifier.symbolConfiguration = .init(pointSize: 14, weight: .semibold)
        magnifier.contentTintColor = .secondaryLabelColor
        field.placeholderString = String(localized: "Search files and apps", comment: "The search box in the Dock: placeholder")
        field.setAccessibilityLabel(String(localized: "Search files and apps", comment: "The search box in the Dock: placeholder"))
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 14)
        field.cell?.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.delegate = self
        let row = NSView()
        for view in [magnifier, field] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            row.addSubview(view)
        }
        NSLayoutConstraint.activate([
            magnifier.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 12),
            magnifier.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            field.leadingAnchor.constraint(equalTo: magnifier.trailingAnchor, constant: 7),
            field.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -10),
            field.centerYAnchor.constraint(equalTo: row.centerYAnchor),
        ])
        return row
    }

    /// The results: ⌘K's rows on glass, rising above the box.
    private func setUpResults() {
        ChoiceList.configure(table, rowHeight: Self.rowHeight, owner: self, action: #selector(clickedRow))
        table.pressed = { [weak self] row in self?.ranker.press(row) }
        let scroll = NSScrollView()
        ChoiceList.configure(scroll, showing: table, insets: NSEdgeInsets(top: 6, left: 0, bottom: 6, right: 0))
        let card = ShadowedGlass(cornerRadius: 18)
        card.glass.contentView = scroll
        results.contentView = card
    }
}

/// A borderless panel that takes typing without making Strata the active app, but only once you've clicked it: on its
/// own it never becomes the key window (macOS would otherwise pick it when Strata comes to the front from the Dock, and
/// open the results).
final class DockSearchPanel: NSPanel {
    private var clicked = false

    override var canBecomeKey: Bool { clicked }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown || event.type == .rightMouseDown { clicked = true }
        super.sendEvent(event)
    }

    override func resignKey() {
        super.resignKey()
        clicked = false
    }
}

// MARK: - What it finds

/// The Dock's search box finds what ⌘K finds without a window to act on (folders you use, places, workspaces, path
/// lookups like `github/acme`), apps, and the commands that work from anywhere. Then, as they arrive: files and folders
/// from the index, plain English understood ("pdfs from last week"), documents whose text matches (on this Mac), and a
/// row that opens the whole search in a window. Folders open in Strata; files and apps open; ⌘Return shows any of them
/// in Strata.
@MainActor
enum DockSearchItems {
    static func items() -> [PaletteItem] {
        folders() + workspaces() + apps() + commands(shortcuts: BrowserServices.shared.shortcuts)
    }

    /// Shows a folder in Strata; anything else, selected in its folder.
    static func show(_ url: URL) {
        (NSApp.delegate as? AppDelegate)?.openFiles([url])
    }

    private static func folders() -> [PaletteItem] {
        let folderIcon = NSWorkspace.shared.icon(for: .folder)
        var seen = Set<String>()
        var items: [PaletteItem] = []
        let services = BrowserServices.shared, places = services.places
        places.refresh()
        for (rank, url) in places.visited(limit: 400).enumerated() where seen.insert(url.path).inserted {
            items.append(PaletteItem(title: Places.displayName(url, copies: services.copies, checks: places), subtitle: Format.tildePath(url.deletingLastPathComponent()),
                                     icon: folderIcon, kind: .folder, boost: max(0, 24 - rank / 2), url: url) { show(url) })
        }
        for place in Places.favorites(preferences: services.preferences, checks: places) + places.snapshot.volumes
        where seen.insert(place.url.path).inserted {
            items.append(PaletteItem(title: place.title, subtitle: Format.tildePath(place.url), icon: IconCache.shared.icon(forPath: place.url.path, folder: true),
                                     kind: .folder, boost: 4, url: place.url) { show(place.url) })
        }
        return items
    }

    private static func workspaces() -> [PaletteItem] {
        let names = BrowserServices.shared.folderNames
        return Workspaces.shared.all.map { workspace in
            let image = NSImage(systemSymbolName: Workspaces.symbol(workspace), accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 15, weight: .regular)) ?? NSImage()
            return PaletteItem(title: workspace.name, subtitle: Workspaces.summary(workspace), icon: image, kind: .workspace,
                               keywords: workspace.tabs.joined().map { names.name(URL(fileURLWithPath: $0)) }, boost: 10) {
                NSApp.activate()
                Workspaces.shared.open(workspace)
            }
        }
    }

    private static func apps() -> [PaletteItem] {
        installedApps().map { app in
            PaletteItem(title: app.name, subtitle: "", icon: IconCache.shared.icon(forPath: app.url.path, folder: true),
                        kind: .app, boost: 6, url: app.url) {
                NSWorkspace.shared.openApplication(at: app.url, configuration: NSWorkspace.OpenConfiguration())
            }
        }
    }

    /// Commands that make sense without a window in front: a window opens for those that need one.
    static func commands(shortcuts: ShortcutStore) -> [PaletteItem] {
        func command(_ definition: StrataCommand, keywords: [String] = [], _ run: @escaping () -> Void) -> PaletteItem {
            let image = definition.image?.withSymbolConfiguration(.init(pointSize: 15, weight: .regular)) ?? NSImage()
            return PaletteItem(title: definition.title, subtitle: "", icon: image, kind: .action,
                               shortcut: definition.shortcut(in: shortcuts), keywords: keywords, commandID: definition.id) {
                NSApp.activate()
                run()
            }
        }
        func send(_ command: StrataCommand) { NSApp.sendAction(command.action, to: nil, from: nil) }
        let delegate = NSApp.delegate as? AppDelegate
        return [
            command(.newWindow) { send(.newWindow) },
            command(.connectToServer, keywords: ["sftp", "s3", "smb"]) { delegate?.withFrontController { $0.connectToServer(nil) } },
            command(.goRecents) { delegate?.withFrontController { $0.goRecents(nil) } },
            command(.showSettings) { send(.showSettings) },
            command(.toggleShelf) { send(.toggleShelf) },
            command(.emptyTrash) { send(.emptyTrash) },
            command(.showShortcuts) { send(.showShortcuts) },
        ]
    }

    /// Of `hits`, those not already found (`known`) that pass `filter`, each hit's item read away from the main thread.
    @concurrent private static func unseen(_ hits: [SemanticHit], known: Set<String>, passing filter: SearchFilter?) async
        -> [SemanticHit] {
        hits.filter { hit in
            !known.contains(hit.url.path) && (filter.map { filter in FileEntry(url: hit.url).map(filter.matches) ?? false } ?? true)
        }
    }

    /// Files and folders from the index (plain English understood), documents whose text matches, and a row that opens
    /// the whole search in a window: on top when the words were read as plain English.
    static func lateItems(_ query: String) async -> [PaletteItem] {
        guard query.count >= 2, !query.hasPrefix("/"), !query.hasPrefix("~"),
              let found = await FileIndex.shared.understand(query, limit: 30), !Task.isCancelled else { return [] }
        let folderIcon = NSWorkspace.shared.icon(for: .folder)
        var items: [PaletteItem] = found.hits.filter { !($0.isPackage && $0.path.hasSuffix(".app")) }.map { hit in
            let entry = FileEntry(hit: hit)
            let isFolder = entry.isFolder
            let matches = Fuzzy.match(query.split(separator: " ").first.map(String.init) ?? query, entry.name)?.indices ?? []
            return PaletteItem(title: entry.name, subtitle: Format.tildePath(entry.url.deletingLastPathComponent()),
                               icon: isFolder ? folderIcon : BrowserServices.shared.thumbnails.icon(for: entry), kind: isFolder ? .folder : .match,
                               fixedScore: max(0, hit.score - 1000) / 2 + 8, titleMatches: matches, url: entry.url) {
                if isFolder { show(entry.url) } else { NSWorkspace.shared.open(entry.url) }
            }
        }
        // Documents whose text matches, as the window's search finds them: a plain-English reading's kinds, sizes and
        // dates must hold for them too.
        let plainNames = found.interpretation == nil && !IndexQuery.parse(query).hasFilters
        if let contentQuery = found.interpretation?.contentQuery ?? (plainNames ? query : nil), contentQuery.count >= 3 {
            var structural = found.interpretation
            structural?.nameContains = []
            structural?.keywords = []
            let known = Set(found.hits.map(\.path))
            // The costliest part (it reads meaning, not just names): not for words already typed over.
            guard !Task.isCancelled else { return [] }
            let hits = await Self.unseen(await BrowserServices.shared.contentIndex.search(contentQuery, limit: 8), known: known,
                                         passing: structural)
            items += PaletteItem.contentMatches(hits) { NSWorkspace.shared.open($0) }
        }
        let summary = found.interpretation?.summary
        let magnifier = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 15, weight: .regular)) ?? NSImage()
        let count = String(localized: "\(found.total) results everywhere", comment: "plural")
        items.append(PaletteItem(title: String(localized: "Search for “\(query)”", comment: "The search box in the Dock: opens the search in a window"),
                                 subtitle: summary.map { "\($0) · \(count)" } ?? count, icon: magnifier, kind: .action,
                                 fixedScore: summary == nil ? 4 : 900) {
            NSApp.activate()
            (NSApp.delegate as? AppDelegate)?.withFrontController { $0.search(query, in: nil) }
        })
        return items
    }

    private static var cachedApps: (apps: [(url: URL, name: String)], until: Date)?
    private static var readingApps: Task<Void, Never>?

    /// Apps in Applications and the system's, with their names, as last read: read again away from the main thread
    /// once that's over a minute old, and first when the Dock's box is turned on.
    private static func installedApps() -> [(url: URL, name: String)] {
        if cachedApps.map({ $0.until.timeIntervalSinceNow <= 0 }) ?? true { readApps() }
        return cachedApps?.apps ?? []
    }

    static func readApps() {
        guard readingApps == nil else { return }
        readingApps = Task {
            cachedApps = (await appsOnDisk(), Date().addingTimeInterval(60))
            readingApps = nil
        }
    }

    @concurrent private static func appsOnDisk() async -> [(url: URL, name: String)] {
        let roots = ["/Applications", "/Applications/Utilities", "/System/Applications", "/System/Applications/Utilities",
                     NSHomeDirectory() + "/Applications"]
        return roots.flatMap { root in
            ((try? FileManager.default.contentsOfDirectory(atPath: root)) ?? []).filter { $0.hasSuffix(".app") }
                .map { URL(fileURLWithPath: root).appending(path: $0) }
        }.map { ($0, FileManager.default.displayName(atPath: $0.path)) }
    }
}

// MARK: - Where the Dock draws the gap

/// The gap's place on screen, and the box shaped from the icon tile beside it.
nonisolated struct DockLayout: Equatable, Sendable {
    /// The spacer tiles, in screen coordinates.
    let gap: NSRect
    /// An app's tile next to them, in screen coordinates: icons sit in the upper part of a tile, the rest is room for
    /// the dot under a running app.
    let tile: NSRect

    /// Measured on macOS 26: an icon is three quarters of its tile's width, centred 56% of the way down the tile, with
    /// corners rounded to 22.5% of its side (continuous, like the icons).
    private var iconSide: CGFloat { tile.width * 0.74 }

    var boxFrame: NSRect {
        let side = iconSide
        let inset = (tile.width - side) / 2
        let centreY = tile.maxY - tile.height * 0.563
        return NSRect(x: gap.minX + inset, y: centreY - side / 2, width: gap.width - inset * 2, height: side).integral
    }

    var cornerRadius: CGFloat { iconSide * 0.225 }
}

/// Reads the Dock through Accessibility: which of its items are Strata's spacer tiles, and where they are now. The
/// list of items (and which of them are the gap) is read again every second or so; their frames every time, so the box
/// keeps up with the Dock sliding in, magnifying or moving to another display. Every question to the Dock is asked on
/// a queue of the reader's own, one at a time: each may take up to `timeout`, and the box asks several times a second.
nonisolated final class DockReader: Sendable {
    private struct State {
        var pid: pid_t = 0
        var list: AXUIElement?
        var items: [AXUIElement] = []
        /// Positions in `items`: the gap, and an app tile beside it to take the icon size from.
        var gapItems: Range<Int>?
        var tileItem: Int?
        var refreshed = Date.distantPast
    }

    private let state = Mutex(State())
    @MainActor private var asking = false
    private let queue = DispatchQueue(label: "dev.strata.dock-reader", qos: .userInitiated)
    /// How long a question to the Dock may take: the system's default is six seconds. Set on the Dock and on this app's
    /// Accessibility as a whole, since what each covers isn't documented.
    private static let timeout: Float = 0.25

    init() {
        queue.async { AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), Self.timeout) }
    }

    /// Reads where the gap is and hands it to `found` on the main thread: nil when it isn't on screen (no
    /// Accessibility access, no gap in the Dock, the Dock hidden, or on the left or right, where a text box doesn't fit
    /// a column of icons). Nothing is asked while a question is still out.
    @MainActor
    func layout(anchor bundleID: String, then found: @escaping @MainActor (DockLayout?) -> Void) {
        guard AXIsProcessTrusted(),
              let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first,
              let primary = NSScreen.screens.first else { return found(nil) }
        let pid = dock.processIdentifier, screens = NSScreen.screens.map(\.frame), top = primary.frame.maxY
        request({ [self] in
            state.withLock { Self.read(&$0, dock: pid, anchor: bundleID, screens: screens, top: top) }
        }, then: found)
    }

    /// The main actor owns admission; it never acquires the cache lock held during Accessibility reads.
    @MainActor @discardableResult
    func request(_ read: @escaping @Sendable () -> DockLayout?, then found: @escaping @MainActor (DockLayout?) -> Void) -> Bool {
        guard !asking else { return false }
        asking = true
        queue.async { [self] in
            let layout = read()
            Task { @MainActor in
                asking = false
                found(layout)
            }
        }
        return true
    }

    private static func read(_ state: inout State, dock pid: pid_t, anchor bundleID: String, screens: [NSRect],
                             top: CGFloat) -> DockLayout? {
        // A Dock started again (Strata changed its tiles, or it crashed) has new items; so does one rearranged.
        if pid != state.pid || Date().timeIntervalSince(state.refreshed) > 1 {
            refresh(&state, pid, anchor: bundleID)
        }
        guard let list = state.list, let listFrame = frame(of: list), listFrame.width > listFrame.height,
              let gapItems = state.gapItems, let tileItem = state.tileItem,
              let first = frame(of: state.items[gapItems.lowerBound]), let last = frame(of: state.items[gapItems.upperBound - 1]),
              let tile = frame(of: state.items[tileItem]) else { return nil }
        // Accessibility measures down from the top of the main screen, AppKit up from its bottom.
        func flipped(_ rect: CGRect) -> NSRect {
            NSRect(x: rect.minX, y: top - rect.maxY, width: rect.width, height: rect.height)
        }
        let gap = flipped(first.union(last))
        // A hidden Dock keeps its tiles just off the edge of the screen.
        guard screens.contains(where: { $0.contains(NSPoint(x: gap.midX, y: gap.midY)) }) else { return nil }
        return DockLayout(gap: gap, tile: flipped(tile))
    }

    private static func refresh(_ state: inout State, _ dockPID: pid_t, anchor bundleID: String) {
        state.refreshed = Date()
        if dockPID != state.pid {
            state.pid = dockPID
            let app = AXUIElementCreateApplication(dockPID)
            AXUIElementSetMessagingTimeout(app, timeout)
            state.list = (attribute(app, kAXChildrenAttribute) as? [AXUIElement])?
                .first { attribute($0, kAXRoleAttribute) as? String == "AXList" }
        }
        let items = state.list.flatMap { attribute($0, kAXChildrenAttribute) as? [AXUIElement] } ?? []
        state.items = items
        // If the Dock just started again, its list isn't there yet: look again next time.
        if items.isEmpty { state.pid = 0 }
        let subroles = items.map { attribute($0, kAXSubroleAttribute) as? String }
        let isSpacer = { (index: Int) in subroles[index] == "AXSpacerDockItem" }
        let isApp = { (index: Int) in subroles[index] == "AXApplicationDockItem" }
        var gapItems: Range<Int>?
        // The Dock lists Finder, then its kept apps in the order of its settings: Strata's tiles are found by their
        // place there, wherever they've been dragged.
        if let run = DockGapTiles.run(in: DockGapTiles.read() ?? []),
           run.upperBound + 1 <= items.count, (run.lowerBound + 1..<run.upperBound + 1).allSatisfy(isSpacer) {
            gapItems = run.lowerBound + 1..<run.upperBound + 1
        } else if let anchor = items.firstIndex(where: { bundleIDOf($0) == bundleID }) ?? (items.isEmpty ? nil : 0) {
            // Not settled yet (the Dock still starting, or its settings not written yet): the spacers after Strata's
            // tile, where they were put.
            let run = (anchor + 1..<items.count).prefix { isSpacer($0) }
            if let lower = run.first, let upper = run.last { gapItems = lower..<upper + 1 }
        }
        state.gapItems = gapItems
        state.tileItem = gapItems.flatMap { gap in
            [gap.lowerBound - 1, gap.upperBound].first { items.indices.contains($0) && isApp($0) }
                ?? items.indices.first(where: isApp)
        }
    }

    private static func bundleIDOf(_ item: AXUIElement) -> String? {
        (attribute(item, kAXURLAttribute) as? URL).flatMap { Bundle(url: $0)?.bundleIdentifier }
    }

    private static func attribute(_ element: AXUIElement, _ name: String) -> AnyObject? {
        var value: AnyObject?
        return AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success ? value : nil
    }

    private static func frame(of element: AXUIElement) -> CGRect? {
        frame(position: attribute(element, kAXPositionAttribute), size: attribute(element, kAXSizeAttribute))
    }

    static func frame(position: AnyObject?, size: AnyObject?) -> CGRect? {
        guard let position, let size, CFGetTypeID(position) == AXValueGetTypeID(),
              CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero, extent = CGSize.zero
        // Check both the CF object type and the structure stored inside it before using Dock geometry.
        guard AXValueGetValue(position as! AXValue, .cgPoint, &origin),
              AXValueGetValue(size as! AXValue, .cgSize, &extent),
              origin.x.isFinite, origin.y.isFinite, extent.width.isFinite, extent.height.isFinite,
              extent.width > 0, extent.height > 0,
              (origin.x + extent.width).isFinite, (origin.y + extent.height).isFinite else { return nil }
        return CGRect(origin: origin, size: extent)
    }
}

// MARK: - The spacer tiles

/// The empty tiles the box sits on, kept in the Dock's own settings. The Dock keeps nothing on a spacer but its kind
/// (no id, no label: it rewrites them), so Strata's gap is told apart by its shape: a half-width spacer, three full
/// ones and another half (four icons wide), a run you'd hardly make by hand. Found wherever it's been dragged; only it
/// is ever taken out.
nonisolated enum DockGapTiles {
    static let shape = ["small-spacer-tile", "spacer-tile", "spacer-tile", "spacer-tile", "small-spacer-tile"]
    private static var domain: CFString { "com.apple.dock" as CFString }
    private static var key: CFString { "persistent-apps" as CFString }

    static func isSpacer(_ tile: [String: Any]) -> Bool {
        ["spacer-tile", "small-spacer-tile"].contains(tile["tile-type"] as? String)
    }

    /// Where Strata's gap is in `apps`: a run of spacers in exactly `shape` (spacers of your own beside it would make it
    /// some other run). Nil when there's none.
    static func run(in apps: [[String: Any]]) -> Range<Int>? {
        var index = 0
        while index < apps.count {
            guard isSpacer(apps[index]) else { index += 1; continue }
            let run = apps[index...].prefix(while: isSpacer)
            if run.map({ $0["tile-type"] as? String ?? "" }) == shape { return index..<index + run.count }
            index += run.count
        }
        return nil
    }

    /// `apps` with Strata's gap, unless it's already somewhere: right after the tile of `bundleID` (at the front when
    /// Strata isn't kept in the Dock). It never touches a spacer of yours, which would make one longer run that isn't
    /// Strata's shape: then it goes right before Strata, or else wherever nearest that has no spacer on either side.
    static func adding(to apps: [[String: Any]], after bundleID: String) -> [[String: Any]] {
        guard run(in: apps) == nil else { return apps }
        let anchor = apps.firstIndex { ($0["tile-data"] as? [String: Any])?["bundle-identifier"] as? String == bundleID }
        let clear = { (position: Int) in
            (position == 0 || !isSpacer(apps[position - 1])) && (position == apps.count || !isSpacer(apps[position]))
        }
        let preferred = anchor.map { [$0 + 1, $0] } ?? [0]
        guard let position = preferred.first(where: clear)
                ?? (0...apps.count).filter(clear).min(by: { abs($0 - preferred[0]) < abs($1 - preferred[0]) }) else { return apps }
        var changed = apps
        changed.insert(contentsOf: shape.map { ["tile-type": $0, "tile-data": [String: Any]()] as [String: Any] }, at: position)
        return changed
    }

    /// `apps` without Strata's gap (spacers of your own stay).
    static func removing(from apps: [[String: Any]]) -> [[String: Any]] {
        var changed = apps
        while let run = run(in: changed) { changed.removeSubrange(run) }
        return changed
    }

    /// The Dock's kept apps, read afresh (it rewrites them when you drag a tile).
    static func read() -> [[String: Any]]? {
        CFPreferencesAppSynchronize(domain)
        return CFPreferencesCopyAppValue(key, domain) as? [[String: Any]]
    }

    static func write(_ apps: [[String: Any]]) {
        CFPreferencesSetAppValue(key, apps as CFArray, domain)
        CFPreferencesAppSynchronize(domain)
    }

    /// The Dock reads its tiles when it starts; macOS starts it again at once.
    static func restartDock() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
        process.arguments = ["Dock"]
        try? process.run()
    }
}
