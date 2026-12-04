import AppKit

/// Folder disclosure owns directory reads. Only choosing a file requests a patch.
final class GitChangesSidebar: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate {
    typealias Node = GitChangesTree.Node
    typealias Reader = @Sendable (GitPathStatus, GitStatusSnapshot) async -> GitFileChanges.FolderContents
    let outline = NSOutlineView()
    let scroll = GitTreeScrollView()
    var onFile: ((GitPathStatus) -> Void)?
    private let snapshot: GitStatusSnapshot
    private let read: Reader
    private var root = GitChangesTree()
    private var branches: [String: GitChangesTree] = [:]
    private var displayedChildren: [String: [Node]] = [:]
    private(set) var requests: [String: Task<Void, Never>] = [:]
    private var expandedFolders = Set<Node>()
    private var version = GitDiffVersion.all
    private var currentPath: String?
    private var applying = false

    init(snapshot: GitStatusSnapshot, read: @escaping Reader = GitFileChanges.untrackedFiles) {
        self.snapshot = snapshot
        self.read = read
        super.init()
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("paths"))
        outline.headerView = nil
        outline.style = .plain
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.autoresizesOutlineColumn = false
        outline.columnAutoresizingStyle = .noColumnAutoresizing
        outline.intercellSpacing.width = 0
        outline.rowHeight = 24
        outline.indentationPerLevel = 12
        outline.backgroundColor = ThemeStyle.surface(.content)
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.action = #selector(clicked)
        scroll.autohidesScrollers = true
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        // Keep the thumb available to a mouse whenever a path extends past the pane.
        scroll.scrollerStyle = .legacy
        scroll.documentView = outline
        scroll.measureWidth = { [weak self] in self?.requiredColumnWidth() ?? 0 }
    }

    isolated deinit { stop() }

    func stop() {
        for request in requests.values { request.cancel() }
        requests.removeAll()
    }

    func install(_ tree: GitChangesTree, version: GitDiffVersion = .all) {
        stop()
        self.version = version
        root = tree
        branches.removeAll()
        displayedChildren.removeAll()
        expandedFolders.removeAll()
        currentPath = nil
        applying = true
        outline.reloadData()
        scroll.rowsChanged()
        applying = false
        guard let file = tree.firstFile, case .file(let entry) = file.content else { return }
        applying = true
        for parent in tree.ancestors(of: file.path) { outline.expandItem(parent) }
        selectIfVisible(file)
        applying = false
        choose(entry)
    }

    private func selectIfVisible(_ node: Node) {
        let row = outline.row(forItem: node)
        if row >= 0 {
            outline.selectRowIndexes([row], byExtendingSelection: false)
            outline.scrollRowToVisible(row)
        }
    }

    private func choose(_ entry: GitPathStatus) {
        guard entry.path != currentPath else { return }
        currentPath = entry.path
        onFile?(entry)
    }

    private func children(of item: Any?) -> [Node] {
        guard let node = item as? Node else { return root.roots }
        guard case .folder = node.content else { return [] }
        return displayedChildren[node.path] ?? (branches[node.scope] ?? root).children(of: node)
    }

    func outlineView(_ view: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int { children(of: item).count }
    func outlineView(_ view: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        let items = children(of: item)
        guard items.indices.contains(index) else { return Node(.message, path: "", title: "", scope: "") }
        return items[index]
    }
    func outlineView(_ view: NSOutlineView, isItemExpandable item: Any) -> Bool {
        guard let node = item as? Node, case .folder = node.content else { return false }
        return true
    }

    func outlineView(_ view: NSOutlineView, shouldSelectItem item: Any) -> Bool {
        guard let node = item as? Node else { return false }
        if case .message = node.content { return false }
        return true
    }

    @objc private func clicked() {
        guard outline.clickedRow >= 0, let node = outline.item(atRow: outline.clickedRow) as? Node,
              case .folder = node.content else { return }
        if outline.isItemExpanded(node) { outline.collapseItem(node) } else { outline.expandItem(node) }
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !applying, outline.selectedRow >= 0, let node = outline.item(atRow: outline.selectedRow) as? Node,
              case .file(let entry) = node.content else { return }
        choose(entry)
    }

    func outlineViewItemWillExpand(_ notification: Notification) {
        guard let node = notification.userInfo?["NSObject"] as? Node, case .folder(let entry?) = node.content,
              branches[node.path] == nil, requests[node.path] == nil else { return }
        showNotice(String(localized: "Loading…"), at: node)
        let tree = branches[node.scope] ?? root
        requests[node.path] = Task { [weak self, snapshot, read] in
            let result = await read(entry, snapshot)
            guard !Task.isCancelled else { return }
            let branch: GitChangesTree?
            if case .files(let files) = result { branch = await tree.expanding(node, with: files) }
            else { branch = nil }
            guard !Task.isCancelled, let self else { return }
            requests[node.path] = nil
            let selected = outline.selectedRow >= 0 ? outline.item(atRow: outline.selectedRow) as? Node : nil
            if let branch {
                branches[node.path] = branch
                displayedChildren[node.path] = branch.roots
                if branch.roots.isEmpty { showNotice(String(localized: "No changes"), at: node) }
            } else {
                let message = switch result {
                case .tooLarge: String(localized: "Too many files to display.")
                default: String(localized: "Couldn’t read this change.")
                }
                showNotice(message, at: node)
            }
            applying = true
            outline.reloadItem(node, reloadChildren: true)
            if let selected, case .file = selected.content, let file = branch?.files[selected.path] {
                for ancestor in branch?.ancestors(of: file.path) ?? [] { outline.expandItem(ancestor) }
                selectIfVisible(file)
            }
            applying = false
            scroll.rowsChanged()
        }
    }

    private func showNotice(_ title: String, at node: Node) {
        let known = (branches[node.scope] ?? root).children(of: node)
        displayedChildren[node.path] = known + [Node(.message, path: "", title: title, scope: node.scope)]
    }

    func outlineViewItemDidExpand(_ notification: Notification) {
        guard let folder = notification.userInfo?["NSObject"] as? Node else { return }
        expandedFolders.insert(folder)
        scroll.rowsChanged()
    }

    func outlineViewItemDidCollapse(_ notification: Notification) {
        guard let folder = notification.userInfo?["NSObject"] as? Node else { return }
        expandedFolders.remove(folder)
        let prefix = folder.path + "/"
        for path in Array(requests.keys) where path == folder.path || path.hasPrefix(prefix) {
            requests.removeValue(forKey: path)?.cancel()
            displayedChildren[path] = nil
            if path != folder.path, let pending = root.folder(at: path), outline.isItemExpanded(pending) {
                outline.collapseItem(pending)
            }
        }
        scroll.rowsChanged()
    }

    /// The tree already measured each sibling group. Resizing the window never measures filenames.
    private func requiredColumnWidth() -> CGFloat {
        var labelWidth = root.rootLabelWidth
        for folder in expandedFolders where outline.row(forItem: folder) >= 0 {
            let tree = branches[folder.scope] ?? root
            var widest = branches[folder.path]?.rootLabelWidth ?? tree.childLabelWidth(of: folder)
            if let notice = displayedChildren[folder.path]?.last, case .message = notice.content {
                widest = max(widest, GitTreeLabel.width(of: notice.title))
            }
            let indentation = CGFloat(outline.level(forItem: folder) + 1) * outline.indentationPerLevel
            labelWidth = max(labelWidth, indentation + widest)
        }
        // Disclosure control, icon, text-field insets, status letter and their spacing.
        return ceil(labelWidth) + 64
    }

    func outlineView(_ view: NSOutlineView, viewFor column: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? Node else { return nil }
        let id = NSUserInterfaceItemIdentifier("gitTreeCell")
        let cell = view.makeView(withIdentifier: id, owner: self) as? GitTreeCell ?? GitTreeCell()
        cell.identifier = id
        cell.show(node, version: version)
        return cell
    }

    func outlineView(_ view: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? { GitFileRow() }
}

/// Keep the outline’s document and column equally wide, including when a legacy scroller takes space.
final class GitTreeScrollView: NSScrollView {
    var measureWidth: (() -> CGFloat)?
    private var needsMeasurement = true
    private var rowWidth: CGFloat = 0
    private var tiling = false

    func rowsChanged() {
        needsMeasurement = true
        needsLayout = true
    }

    override func layout() {
        super.layout()
        if needsMeasurement { tile() }
    }

    override func tile() {
        guard !tiling else { return }
        tiling = true
        defer { tiling = false }
        super.tile()
        guard let outline = documentView as? NSOutlineView, let column = outline.outlineTableColumn else { return }
        if needsMeasurement {
            needsMeasurement = false
            rowWidth = measureWidth?() ?? 0
        }
        let width = max(rowWidth, contentSize.width)
        if column.width != width { column.width = width }
        if outline.frame.width != width { outline.setFrameSize(NSSize(width: width, height: outline.frame.height)) }
        let overflows = rowWidth > contentSize.width
        if hasHorizontalScroller != overflows { hasHorizontalScroller = overflows }
        super.tile()
    }
}

private final class GitTreeCell: NSTableCellView {
    private let icon = NSImageView()
    private let name = NSTextField(labelWithString: "")
    private let badge = NSTextField(labelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        textField = name
        name.font = GitTreeLabel.font
        name.lineBreakMode = .byTruncatingMiddle
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        badge.font = .monospacedSystemFont(ofSize: 11, weight: .semibold)
        for item in [icon, name, badge] {
            item.translatesAutoresizingMaskIntoConstraints = false
            addSubview(item)
            item.centerYAnchor.constraint(equalTo: centerYAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor), icon.widthAnchor.constraint(equalToConstant: 15),
            name.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 5),
            name.trailingAnchor.constraint(lessThanOrEqualTo: badge.leadingAnchor, constant: -3),
            badge.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
        ])
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    func show(_ node: GitChangesTree.Node, version: GitDiffVersion) {
        name.stringValue = node.title
        badge.stringValue = ""
        switch node.content {
        case .file(let entry):
            icon.image = NSImage(systemSymbolName: "doc", accessibilityDescription: nil)
            icon.contentTintColor = .secondaryLabelColor
            let state = version.state(of: entry) ?? entry.state
            badge.stringValue = state.letter
            badge.textColor = state.color
            toolTip = GitDiffText.visible(node.path) + " · " + state.title
        case .folder:
            icon.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
            icon.contentTintColor = ThemeStyle.accent
            toolTip = GitDiffText.visible(node.path)
        case .message:
            icon.image = nil
            toolTip = node.title
        }
        setAccessibilityLabel(toolTip)
    }
}

private final class GitFileRow: NSTableRowView {
    // A soft selection keeps file-status colors legible when the review window is active or inactive.
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }

    override func drawSelection(in dirtyRect: NSRect) {
        let selection = bounds.insetBy(dx: 4, dy: 1)
        ThemeStyle.accent.withAlphaComponent(0.16).setFill()
        NSBezierPath(roundedRect: selection, xRadius: 5, yRadius: 5).fill()
    }
}
