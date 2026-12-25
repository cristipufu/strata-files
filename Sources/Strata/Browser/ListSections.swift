import AppKit

/// A heading has outline identity but no URL. The files below it remain real root nodes,
/// so expanding a folder and resolving a file command use the same hierarchy as an ungrouped list.
final class ListGroupHeading {
    let group: FileGroup
    init(_ group: FileGroup) { self.group = group }
}

final class ListSections {
    private var headings: [FilePathKey: ListGroupHeading] = [:]
    private(set) var roots: [AnyObject]?
    private(set) var grouping: FolderGrouping = .none

    func update(_ files: [FileNode], grouping: FolderGrouping) {
        self.grouping = grouping
        guard grouping != .none else {
            roots = nil
            headings.removeAll()
            return
        }
        let sections = FileGroup.sections(files, grouping: grouping, entry: \.entry)
        var ordered: [AnyObject] = []
        ordered.reserveCapacity(files.count + sections.count)
        var current: [FilePathKey: ListGroupHeading] = [:]
        for (group, files) in sections {
            let key = group.viewportKey
            let heading = headings[key] ?? ListGroupHeading(group)
            current[key] = heading
            ordered.append(heading)
            ordered.append(contentsOf: files)
        }
        headings = current
        roots = ordered
    }

    func viewportKey(_ item: Any?) -> FilePathKey? {
        if let heading = item as? ListGroupHeading { return heading.group.viewportKey }
        return (item as? FileNode)?.entry.fileViewKey
    }

    func heading(for key: FilePathKey) -> ListGroupHeading? { headings[key] }
}

extension BrowserViewController {
    var canGroupFiles: Bool { effectiveMode.supportsGrouping && canCustomizeFolderPresentation }
    var activeGrouping: FolderGrouping { effectiveMode.supportsGrouping && !isShowingResults ? grouping : .none }
    var listGrouping: FolderGrouping { effectiveMode == .list ? activeGrouping : .none }

    @objc func groupBy(_ sender: NSMenuItem) {
        guard canGroupFiles, let raw = sender.representedObject as? String, let grouping = FolderGrouping(rawValue: raw) else { return }
        customizeFolderPresentation { $0.grouping = grouping }
    }

    var listIsReady: Bool { isViewLoaded && outlineView.dataSource === self }

    // Expanded folders add visible rows, but insertions and moves address only the root's children.
    private var canUpdateListRoots: Bool {
        listIsReady && !rows.isEmpty && listGrouping == .none && listSections.roots == nil
            && outlineView.numberOfChildren(ofItem: nil) == rows.count
    }

    func reloadList() {
        guard listIsReady else { return }
        listSections.update(rows, grouping: listGrouping)
        outlineView.reloadData()
    }

    func replaceList(with entries: [FileEntry], incremental: Bool, install: () -> Void) {
        guard incremental, filter.isEmpty, canUpdateListRoots,
              let inserted = FileInsertions.plan(from: rows.map(\.entry), to: entries) else {
            install()
            reloadList()
            return
        }
        guard !inserted.isEmpty else { return install() }
        // AppKit may first ask for the old children in beginUpdates. Publish the new ones inside the batch.
        outlineView.beginUpdates()
        install()
        outlineView.insertItems(at: inserted, inParent: nil, withAnimation: [])
        outlineView.endUpdates()
    }

    func moveListRoots(to sorted: [FileNode]) -> Bool {
        guard effectiveMode == .list, canUpdateListRoots, let moves = BrowserRowMoves.plan(from: rows, to: sorted) else { return false }
        guard !moves.isEmpty else { return true }
        outlineView.beginUpdates()
        for move in moves {
            outlineView.moveItem(at: move.from, inParent: nil, to: move.to, inParent: nil)
        }
        listing.reorderRoots(sorted)
        outlineView.endUpdates()
        return true
    }

    func updateListGrouping() {
        guard listIsReady, !inlineRename.isEditing, listSections.grouping != listGrouping else { return }
        let revision = navigationRevision
        let selection = selectedURLs
        let expanded = visibleExpandedFolders
        let viewport = TableViewport.capture(outlineView, key: listSections.viewportKey)
        let wasApplying = isApplyingListing
        isApplyingListing = true
        defer { isApplyingListing = wasApplying }
        reloadList()
        guard navigationRevision == revision else { return }
        for node in expanded { outlineView.expandItem(node) }
        restoreSelection(selection)
        if navigationRevision == revision { restoreListViewport(viewport) }
    }

    func restoreListViewport(_ viewport: TableViewport?) {
        viewport?.restore(in: outlineView) { key in
            if let heading = listSections.heading(for: key) { return outlineView.row(forItem: heading) }
            return listing.node(forKey: key).map { outlineView.row(forItem: $0) }
        }
    }
}
