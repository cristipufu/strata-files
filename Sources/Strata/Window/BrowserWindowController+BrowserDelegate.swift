import AppKit

extension BrowserWindowController: BrowserViewControllerDelegate {
    func browser(_ browser: BrowserViewController, navigateTo url: URL) {
        guard !isClosed, let owner = tab(of: browser) else { return }
        guard isOnShow(owner) else { return go(.folder(url.lexicallyStandardized), in: owner) }
        activate(owner)
        navigate(to: url)
    }

    func browser(_ browser: BrowserViewController, openInNewTab folder: URL) {
        guard !isClosed, let side = panes.firstIndex(where: { $0.browser === browser }) else { return }
        openPaneTab(at: folder, inSide: side)
    }

    func browserOpenEnclosingFolder(_ browser: BrowserViewController) -> Bool {
        guard !isClosed, let owner = panes.first(where: { $0.browser === browser }), case .folder = owner.destination else { return false }
        activate(owner)
        goToEnclosingFolder(nil)
        return true
    }

    func browser(_ browser: BrowserViewController, showArchiveCopy folder: URL) {
        // An archive opens in the pane that asked for it, even if the other pane was focused meanwhile.
        guard !isClosed, let owner = tab(of: browser) else { return }
        go(.folder(folder.lexicallyStandardized), in: owner)
    }

    func browser(_ browser: BrowserViewController, openingArchive archive: URL?, stop: (() -> Void)?) {
        guard !isClosed, let owner = tab(of: browser) else { return }
        guard archive != nil || owner.notices.archive != nil else { return }
        owner.notices.archive = archive.map { .init(url: $0, revision: browser.archiveOpenRevision, stop: stop) }
        if isOnShow(owner) { updatePaneBars() }
    }

    func browserWillReload(_ browser: BrowserViewController) {
        guard !isClosed, let owner = tab(of: browser), owner.notices.problem != nil else { return }
        owner.notices.problem = nil
        if isOnShow(owner) { updatePaneBars() }
    }

    func browserVisibleFoldersDidChange(_ browser: BrowserViewController) {
        guard !isClosed, let owner = tab(of: browser), isOnShow(owner) else { return }
        split.sidebar.updateCloudActivity()
        if owner.notices.problem != nil { updatePaneBars() }
    }

    func browser(_ browser: BrowserViewController, reveal url: URL) {
        guard !isClosed, let owner = tab(of: browser) else { return }
        go(.folder(url.deletingLastPathComponent().lexicallyStandardized), in: owner, select: url)
    }

    /// The folders every window's panes show, in their tabs in the background too, with those expanded in List view
    /// and every column's.
    static func foldersShown() -> Set<String> {
        var shown: Set<String> = []
        for case let controller as BrowserWindowController in NSApp.windows.compactMap(\.windowController) {
            for pane in controller.allPanes {
                for folder in pane.browser.foldersShown { shown.insert(folder.lexicallyStandardized.path) }
            }
        }
        return shown
    }

    /// Archive copies shown in any window's panes (their top folders), which pruning must leave alone.
    static func archiveCopiesShown() -> Set<String> {
        archiveCopiesShown(in: NSApp.windows.compactMap { $0.windowController as? BrowserWindowController })
    }

    /// Archive copies `controllers` show (their top folders), in tabs in the background too.
    static func archiveCopiesShown(in controllers: [BrowserWindowController]) -> Set<String> {
        var shown: Set<String> = []
        for controller in controllers {
            for pane in controller.allPanes {
                if let folder = pane.browser.directory, let (_, top) = ArchiveCache.archive(containing: folder) {
                    shown.insert(top.lexicallyStandardized.path)
                }
            }
        }
        return shown
    }

    /// One Back step for a whole spring-loaded dive, and the folders passed through don't count as visits.
    func browser(_ browser: BrowserViewController, springLoadTo url: URL, drag: Int) {
        guard let owner = panes.first(where: { $0.browser === browser }) else { return }
        activate(owner)
        let firstHop = owner.springDrag != drag
        owner.springDrag = drag
        go(.folder(url.lexicallyStandardized), recordHistory: firstHop, countVisit: false)
    }

    func browserShowInspector(_ browser: BrowserViewController) {
        guard !isClosed, let owner = panes.first(where: { $0.browser === browser }) else { return }
        activate(owner)
        window?.makeFirstResponder(browser.focusView)
        split.inspectorItem.isCollapsed = false
        refreshPanels()
    }

    func browserSelectionDidChange(_ browser: BrowserViewController) {
        invalidateComparisonsIfNeeded()
        if browser === pane.browser { refreshPanels() }
    }

    func browserStatusDidChange(_ browser: BrowserViewController) {
        guard panes.contains(where: { $0.browser === browser }) else { return }
        refreshStatus()
    }

    func browserContentDidChange(_ browser: BrowserViewController) {
        invalidateComparisonsIfNeeded()
        if browser === pane.browser {
            refreshPanels()
        } else if let owner = panes.first(where: { $0.browser === browser }) {
            updatePaneStatus(owner)
        } else {
            return updateTabStrips()
        }
        updateHeaders()
    }

    /// Column view went deeper: show that folder in the path bar and title, without a new history entry.
    func browser(_ browser: BrowserViewController, landedAt folder: URL, asked: URL) {
        guard let p = tab(of: browser), p.destination == .folder(asked) else { return }
        if folder != asked {
            p.settle(at: folder)
            p.history.arrived(at: .folder(folder))
            p.readFolderEntry(folder) { [weak self, weak p] in self?.refreshPanelsIfFocused(p) }
            if p === pane { updateChrome() } else if isOnShow(p) { updateHeaders() } else { updateTabStrips() }
        }
        // An archive's copy is temporary: it doesn't become a frequent place or where the next window opens.
        guard !ReadOnlyCopies.contains(folder, copies: services.copies) else { return }
        if p.countsVisitOnLanding { services.visits.record(folder) }
        p.countsVisitOnLanding = false
        if isOnShow(p) { services.preferences.lastLocation = folder }
    }

    func browser(_ browser: BrowserViewController, columnLocationChanged url: URL) {
        guard let owner = tab(of: browser), case .folder = owner.destination else { return }
        if (owner.columnLocation ?? owner.location).fileViewKey != url.fileViewKey {
            owner.browser.noteNavigationContextChanged()
            owner.opening.cancel()
            owner.notices.stop()
        }
        owner.columnLocation = url
        owner.readFolderEntry(url) { [weak self, weak owner] in self?.refreshPanelsIfFocused(owner) }
        guard isOnShow(owner) else { return updateTabStrips() }
        updateHeaders()
        guard owner === pane else { return }
        pathBar.url = url
        updateGitChrome(on: pathBar, destination: owner.destination, location: url)
        window?.title = Places.displayName(url, copies: services.copies, names: services.folderNames)
        refreshPanels()
    }
}
