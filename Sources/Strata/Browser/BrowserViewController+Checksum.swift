import AppKit

extension BrowserViewController {
    var canCopyChecksum: Bool {
        !isLoadingFolder && !isEditingText && !selectedEntries.isEmpty && !isOnServer && !isInsideArchive
            && selectedEntries.allSatisfy { FileChecksum.supports($0, in: services) }
    }

    func checksumMenu(for selection: SelectionTarget) -> NSMenuItem {
        let item = NSMenuItem(title: String(localized: "Copy Checksum"), action: nil, keyEquivalent: "")
        item.image = NSImage(systemSymbolName: "number", accessibilityDescription: nil)
        let menu = NSMenu()
        for algorithm in FileChecksum.allCases {
            let choice = menu.addItem(withTitle: algorithm.rawValue, action: #selector(copyChecksum(_:)), keyEquivalent: "")
            choice.target = self
            choice.representedObject = selection
        }
        item.submenu = menu
        return item
    }

    func cancelChecksum() {
        guard checksumRequest.task != nil else { return }
        checksumRequest.cancel()
        footerDidChange()
    }

    @objc func copyChecksum(_ sender: NSMenuItem) {
        guard let selection = sender.representedObject as? SelectionTarget, selection.matches(self),
              canCopyChecksum, let algorithm = FileChecksum(rawValue: sender.title) else { return }
        let clipboard = services.clipboard
        let change = clipboard.pasteboard.changeCount
        checksumProgress = 0
        checksumRequest.start(selectedEntries, algorithm: algorithm, progress: { [weak self] fraction in
            self?.checksumProgress = fraction
            self?.footerDidChange()
        }) { [weak self] result in
            guard let self else { return }
            defer { footerDidChange() }
            guard selection.matches(self), clipboard.pasteboard.changeCount == change else { return }
            switch result {
            case .success(let text): clipboard.copyText(text)
            case .failure(let error):
                guard let window = commandWindow, FileAlerts.canStillAsk(in: window) else { return }
                let alert = NSAlert()
                alert.messageText = String(localized: "This file couldn’t be read.")
                alert.informativeText = error.localizedDescription
                presentAlert(alert, window) { _ in }
            }
        }
        commandWork = checksumRequest.task
        footerDidChange()
    }
}
