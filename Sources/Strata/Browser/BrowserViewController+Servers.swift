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
        guard let target = targetDirectory, let (server, top) = services.remote.copies.server(containing: target) else { return false }
        return server.browsesBuckets && target.lexicallyStandardized == top
    }

    var commandWindow: NSWindow? { viewIfLoaded?.window }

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
              server.kind == .sftp, let path = RemoteCopies.remotePath(of: entry.url, top: top),
              let window = viewIfLoaded?.window, window.attachedSheet == nil else { return }
        let target = (sender as? NSMenuItem)?.representedObject as? SelectionTarget ?? SelectionTarget(browser: self, urls: [entry.url])
        guard target.matches(self) else { return }
        let url = entry.url
        let current = { [weak self, weak window] in
            guard let self, let window, viewIfLoaded?.window === window, target.matches(self) else { return false }
            return services.remote.copies.server(containing: url)?.server == server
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
        guard PaneCommandAvailability.answer(for: StrataCommand.copyDownloadLink.action, represented: nil, in: self).isEnabled,
              let url = selectedEntries.first?.url, let window = commandWindow, window.attachedSheet == nil,
              let (server, _) = services.remote.copies.server(containing: url) else { return }
        let selection = (sender as? NSMenuItem)?.representedObject as? SelectionTarget ?? SelectionTarget(browser: self, urls: [url])
        guard selection.matches(self) else { return }
        downloadLinkTask?.cancel()
        let current = { [weak self, weak window] in
            guard let self, let window, commandWindow === window, selection.matches(self) else { return false }
            return services.remote.copies.server(containing: url)?.server == server
        }
        let alert = NSAlert()
        alert.messageText = StrataCommand.copyDownloadLink.title
        alert.informativeText = String(localized: "Anyone with the link can download this file until it expires.")
        let expiry = NSPopUpButton()
        expiry.setAccessibilityLabel(String(localized: "Expires"))
        for hours in [1, 24, 168] {
            expiry.addItem(withTitle: Duration.seconds(hours * 3600).formatted(.units(allowed: [.hours], width: .wide)))
            expiry.lastItem?.tag = hours * 3600
        }
        alert.accessoryView = expiry
        alert.addButton(withTitle: String(localized: "Copy"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.beginSheetModal(for: window) { [weak self, weak window] response in
            guard response == .alertFirstButtonReturn, let self, current(), let seconds = expiry.selectedItem?.tag else { return }
            let files = services.remote.files
            downloadLinkTask = Task { [weak self, weak window] in
                do {
                    let link = try await files.downloadLink(for: url, expected: server, expires: seconds)
                    guard !Task.isCancelled, current() else { return }
                    self?.services.clipboard.copyText(link.absoluteString)
                } catch {
                    guard !Task.isCancelled, !(error is CancellationError), current(), let window, window.attachedSheet == nil else { return }
                    NSAlert(error: error).beginSheetModal(for: window, completionHandler: nil)
                }
            }
        }
    }
}
