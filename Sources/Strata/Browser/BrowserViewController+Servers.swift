import AppKit

/// Whether the browser shows a server's files, and what its server commands (`ServerCommands`) need of it.
extension BrowserViewController: BrowserCommandContext {
    /// The folder shown (or the column with focus) is on a saved server, and so is everything selected. (Not Strata's
    /// Servers folder itself, nor what a removed server left behind.)
    var isOnServer: Bool {
        let copies = services.remote.copies
        guard let target = targetDirectory, copies.server(containing: target) != nil else { return false }
        return selectedURLs.allSatisfy { copies.server(containing: $0) != nil }
    }

    /// The kind of server this pane shows, if any (Open in Terminal: a shell over ssh, none for a bucket).
    var serverKind: RemoteServer.Kind? {
        targetDirectory.flatMap { services.remote.copies.server(containing: $0)?.server.kind }
    }

    var isAtBucketDirectory: Bool {
        targetDirectory.flatMap { services.remote.copies.account(at: $0) } != nil
    }

    var canChangeServerSelection: Bool {
        !serverCommands.isCheckingDeletion && serverCommands.canStart(.init(items: selectedURLs))
    }

    var canCreateOnServer: Bool {
        guard let targetDirectory else { return false }
        return serverCommands.canStart(.init(creatingIn: targetDirectory))
    }

    /// Path-based selection restoration would silently select a replacement with the same name. Retire
    /// outstanding approvals in every affected pane before the queue releases those paths.
    @objc func serverFilesChanged(_ note: Notification) {
        guard let change = ServerCommands.FolderChange.received(note), let folder = targetDirectory,
              serverKind != nil, change.scope.affects(folder) else { return }
        let scope = change.scope
        serverCommands.waitForListing(in: folder, after: scope)
        let visit = navigationRevision
        let selection = selectedURLs
        let remaining = selection.filter { !scope.includes($0) }
        if remaining.count != selection.count {
            invalidateSelectionDecisions()
            if effectiveMode == .columns, remaining.isEmpty {
                columnController?.clearActiveSelection()
            } else {
                restoreSelection(remaining)
            }
        }
        guard isOnShow(), targetDirectory?.fileViewKey == folder.fileViewKey else { return }
        // Clearing a selected folder in Columns can end the presentation that requested the change.
        if navigationRevision != visit || change.origin !== self { refreshServerFolder() }
    }

    func refreshServerFolder() {
        if effectiveMode == .columns, columnController?.reloadActiveChild(invalidateCopy: false) == true { return }
        refresh()
    }

    var commandWindow: NSWindow? { viewIfLoaded?.window }

    /// Where a transfer the user started asks and reports, whichever tab is on show: its job's questions belong to it,
    /// not to the tab.
    var transferWindow: NSWindow? { viewIfLoaded?.window ?? owningWindow() }

    var presentAlert: BrowserWindows.Alert { services.windows.alert }

    /// Open in Terminal on an SFTP server, in the folder selected or the one shown.
    func openTerminalOnServer() -> Bool {
        let selected = selectedEntries
        return serverCommands.openTerminal(in: selected.count == 1 && selected[0].isFolder ? selected[0].url : targetDirectory)
    }
}

extension BrowserViewController {
    @objc func editRemoteFile(_ sender: Any?) {
        guard PaneCommandAvailability.answer(for: #selector(editRemoteFile(_:)), represented: nil, in: self).isEnabled,
              let entry = selectedEntries.first, let (server, top) = services.remote.copies.server(containing: entry.url),
              server.kind == .sftp, let path = services.remote.copies.serverPath(of: entry.url, top: top),
              let window = viewIfLoaded?.window, window.attachedSheet == nil else { return }
        let target = (sender as? NSMenuItem)?.representedObject as? SelectionTarget ?? SelectionTarget(browser: self, urls: [entry.url])
        guard target.matches(self) else { return }
        let url = entry.url
        let current = { [weak self, weak window] in
            guard let self, let window, viewIfLoaded?.window === window, target.matches(self) else { return false }
            let copies = services.remote.copies
            return copies.server(containing: url)?.server == server && copies.serverPath(of: url, top: top)?.utf8.elementsEqual(path.utf8) == true
        }
        let picker = NSOpenPanel()
        picker.allowedContentTypes = [.applicationBundle]
        picker.canChooseDirectories = false
        picker.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        picker.prompt = String(localized: "Open With")
        picker.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let app = picker.url, let self, current() else { return }
            cancelEditorPreparation?()
            cancelEditorPreparation = services.remoteEditors.open(server: server, path: path, editor: app, origin: current)
        }
    }
}

extension BrowserViewController {
    @objc func copyDownloadLink(_ sender: Any?) {
        guard let action = objectAction(sender) else { return }
        action.chooseDownloadLink()
    }

    @objc func showObjectDetails(_ sender: Any?) {
        guard let action = objectAction(sender) else { return }
        action.showDetails()
    }

    private func objectAction(_ sender: Any?) -> ObjectActions? {
        guard PaneCommandAvailability.answer(for: StrataCommand.objectDetails.action, represented: nil, in: self).isEnabled,
              let url = selectedEntries.first?.url, let window = commandWindow, window.attachedSheet == nil,
              let (server, _) = services.remote.copies.server(containing: url) else { return nil }
        let selection = (sender as? NSMenuItem)?.representedObject as? SelectionTarget ?? SelectionTarget(browser: self, urls: [url])
        guard selection.matches(self) else { return nil }
        objectActions?.cancel()
        let action = ObjectActions(browser: self, window: window, selection: selection, url: url, server: server)
        objectActions = action
        return action
    }
}
