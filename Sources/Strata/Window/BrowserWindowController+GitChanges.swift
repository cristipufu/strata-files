import AppKit

extension BrowserWindowController {
    func gitChange(in origin: BrowserViewController) -> (GitStatusSnapshot, GitPathStatus)? {
        guard !isClosed, services.git.isEnabled, window?.attachedSheet == nil, !origin.isLoadingFolder,
              panes.contains(where: { $0.browser === origin }), origin.selectedEntries.count == 1,
              let file = origin.selectedEntries.first, !file.isFolder, !ReadOnlyCopies.contains(file.url, copies: services.copies),
              let snapshot = services.git.snapshot(containing: file.url.deletingLastPathComponent()), snapshot.isComplete,
              let entry = snapshot.change(forFile: file.url) else { return nil }
        return (snapshot, entry)
    }

    private func gitOrigin(_ sender: Any?) -> BrowserViewController? {
        guard let selection = (sender as? NSMenuItem)?.representedObject as? BrowserViewController.SelectionTarget else { return browser }
        guard let origin = selection.browser, selection.matches(origin) else { return nil }
        return origin
    }

    func canShowGitChanges(_ sender: Any?) -> Bool { gitOrigin(sender).flatMap(gitChange) != nil }

    @objc func showGitChanges(_ sender: Any?) {
        guard let origin = gitOrigin(sender), let (snapshot, entry) = gitChange(in: origin) else { return }
        services.gitChanges.open(snapshot, folder: "", filter: .all, initial: entry)
    }

    func showGitChanges(in folder: URL, filter: GitChangesFilter) {
        guard !isClosed, services.git.isEnabled, window?.attachedSheet == nil, let snapshot = services.git.snapshot(containing: folder),
              snapshot.isComplete, let relative = snapshot.relativePath(folder) else { return }
        services.gitChanges.open(snapshot, folder: relative, filter: filter)
    }
}
