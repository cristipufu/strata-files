import AppKit
import StrataModel
import StrataSupport

extension BrowserViewController {
    @objc func reloadFolder(_ sender: Any?) {
        delegate?.browserWillReload(self)
        if serverKind != nil, effectiveMode == .columns, columnController?.reloadActiveChild(invalidateCopy: true) == true { return }
        reloadRootFolder()
    }

    private func reloadRootFolder() {
        for node in nodes where node.entry.isDirectory { FolderSizer.invalidate(node.url) }
        if let repository = watching.git?.repository { services.git.refresh(repository, force: true) }
        // Invalidation and the following read belong to the same request, cancelled together on navigation.
        refresh(invalidateCopy: true)
    }

    /// A listing failure can belong to a deeper column or expanded row that never took focus.
    private enum VisibleListing {
        case root
        case childColumn(ColumnBrowserViewController)
        case expanded(FileNode)
    }

    private func visibleListing(of folder: URL) -> VisibleListing? {
        guard !isShowingResults, let directory else { return nil }
        let key = folder.lexicallyStandardized.fileViewKey
        if directory.lexicallyStandardized.fileViewKey == key { return .root }
        switch effectiveMode {
        case .columns:
            guard let columnController, columnController.showsChild(folder) else { return nil }
            return .childColumn(columnController)
        case .list:
            guard let node = node(for: folder), outlineView.isItemExpanded(node), outlineView.row(forItem: node) >= 0 else { return nil }
            return .expanded(node)
        default: return nil
        }
    }

    func showsListing(of folder: URL) -> Bool { visibleListing(of: folder) != nil }

    func retryListing(of folder: URL) {
        guard let listing = visibleListing(of: folder) else { return }
        delegate?.browserWillReload(self)
        switch listing {
        case .root: reloadRootFolder()
        case .childColumn(let columns): columns.retryChild(folder)
        case .expanded(let node): loadChildren(of: node, invalidateCopy: true)
        }
    }
}
