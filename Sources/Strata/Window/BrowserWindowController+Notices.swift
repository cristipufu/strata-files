import AppKit

extension BrowserWindowController {
    func updatePaneBars() {
        guard !isClosed else { return }
        var toolbar: PaneAccessory?
        for side in sides {
            let bar = accessory(for: side.pane)
            side.container.showHeaderAccessory(isDualPane ? bar : nil)
            if !isDualPane { toolbar = bar }
        }
        split.showAccessory(toolbar)
    }

    var barPlacement: PaneAccessory.Placement { isDualPane ? .header : .toolbar }

    private func accessory(for owner: Pane) -> PaneAccessory? {
        let notices = owner.notices
        if let request = owner.opening.request, let message = owner.opening.notice {
            return notices.show(.opening(ObjectIdentifier(request)), at: barPlacement) { bar in
                bar.show(symbol: message.symbol, text: message.text, button: String(localized: "Cancel")) { [weak self, weak owner] in
                    guard let self, let owner, !isClosed, isOnShow(owner), owner.opening.cancel(request) else { return }
                    if pane === owner { split.sidebar.restoreLocation() }
                }
            }
        }
        if let archive = notices.archive {
            if archive.revision == owner.browser.archiveOpenRevision { return archiveBar(archive, in: owner) }
            notices.archive = nil
        }
        switch owner.destination {
        case .folder(let url):
            let shown = (owner.browser.mode == .columns ? owner.columnLocation : nil) ?? url
            return folderBar(over: shown, in: owner)
        case .search(let text, let scope):
            notices.dismiss()
            return searchBar(for: owner, text: text, scope: scope)
        case .duplicates, .recents, .computer:
            notices.dismiss()
            return nil
        }
    }

    private func archiveBar(_ archive: PaneNotices.Archive, in owner: Pane) -> NoticeBar {
        owner.notices.show(.archive(archive.id), at: barPlacement) { bar in
            bar.show(symbol: "archivebox", text: String(localized: "Opening “\(archive.url.lastPathComponent)”…"),
                     button: archive.stop == nil ? nil : String(localized: "Stop", comment: "Button: stop opening an archive")) { [weak self, weak owner] in
                guard let self, let owner, !isClosed, isOnShow(owner), owner.notices.archive?.id == archive.id,
                      owner.browser.archiveOpenRevision == archive.revision else { return }
                archive.stop?()
            }
        }
    }

    private func folderBar(over folder: URL, in owner: Pane) -> NoticeBar? {
        let notices = owner.notices
        notices.visit(folder) { [weak self, weak owner] in
            guard let self, let owner, isOnShow(owner) else { return }
            updatePaneBars()
        }
        if case .tryAgain(let failed) = notices.problem?.action, !owner.browser.showsListing(of: failed) {
            notices.problem = nil
        }
        guard let notice = notices.problem ?? notices.otherTrashes
                ?? FolderNotice.over(folder, containers: services.copies.containerCopies, servers: services.remote.copies) else {
            notices.dismiss()
            return nil
        }
        return notices.show(.folder(notice), at: barPlacement) { bar in
            let revision = owner.navigationRevision
            bar.show(symbol: notice.symbol, text: notice.text, compact: notice.shortText,
                     button: notice.button) { [weak self, weak owner] in
                guard let self, let owner, !isClosed, isOnShow(owner), owner.navigationRevision == revision,
                      owner.opening.notice == nil, case .folder = owner.destination else { return }
                carryOut(notice.action, in: owner)
            }
        }
    }

    @objc func containerCopyProblem(_ notification: Notification) {
        guard !isClosed, let folder = notification.userInfo?["folder"] as? URL,
              let message = notification.userInfo?["message"] as? String,
              let root = notification.userInfo?["copyRoot"] as? String,
              root == services.copies.remoteCopies.root.path || root == services.copies.containerCopies.root.path else { return }
        let notice = FolderNotice.problem(message, in: folder, servers: services.remote.copies)
        for owner in panes where owner.browser.showsListing(of: folder) {
            guard case .folder = owner.destination, owner.opening.notice == nil, owner.notices.archive == nil else { continue }
            owner.notices.problem = notice
        }
        updatePaneBars()
    }

    private func carryOut(_ action: FolderNotice.Action, in owner: Pane) {
        switch action {
        case .reload: owner.browser.reloadFolder(nil)
        case .tryAgain(let folder): owner.browser.retryListing(of: folder)
        case .disconnect(let server): disconnectServer(server)
        case .extract(let archive): owner.browser.extractArchive(archive)
        case .show(let place): go(.folder(place.lexicallyStandardized), in: owner)
        }
    }
}
