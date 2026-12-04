import AppKit

/// One selection in one window owns the request, its sheets, and any eventual clipboard write.
final class ObjectActions {
    private weak var browser: BrowserViewController?
    private weak var window: NSWindow?
    private let selection: BrowserViewController.SelectionTarget
    private let url: URL
    private let server: RemoteServer
    private let files: RemoteFiles
    private var task: Task<Void, Never>?
    private weak var sheet: NSWindow?

    init(browser: BrowserViewController, window: NSWindow, selection: BrowserViewController.SelectionTarget,
         url: URL, server: RemoteServer) {
        self.browser = browser
        self.window = window
        self.selection = selection
        self.url = url
        self.server = server
        files = browser.services.remote.files
    }

    private var current: Bool {
        guard let browser, let window, browser.commandWindow === window, selection.matches(browser) else { return false }
        return browser.services.remote.copies.server(containing: url)?.server == server
    }

    func cancel() {
        task?.cancel()
        task = nil
        if let sheet, let window, sheet.sheetParent === window { window.endSheet(sheet, returnCode: .cancel) }
    }

    isolated deinit { task?.cancel() }

    private func present(_ alert: NSAlert, completion: @escaping (NSApplication.ModalResponse) -> Void) {
        guard current, let window, window.attachedSheet == nil else { return }
        sheet = alert.window
        alert.beginSheetModal(for: window) { [weak self] reply in
            guard let self, current else { return }
            sheet = nil
            completion(reply)
        }
    }

    private func read<Value: Sendable>(_ operation: @escaping @Sendable () async throws -> Value,
                                       then: @escaping (ObjectActions, Value) -> Void) {
        task?.cancel()
        task = Task { [weak self] in
            do {
                try Task.checkCancellation()
                let result = try await operation()
                guard !Task.isCancelled, let self, current else { return }
                then(self, result)
            } catch {
                guard !Task.isCancelled, !(error is CancellationError), let self, current else { return }
                present(NSAlert(error: error)) { _ in }
            }
        }
    }

    func chooseDownloadLink() {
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
        present(alert) { [weak self] reply in
            guard reply == .alertFirstButtonReturn, let self, let seconds = expiry.selectedItem?.tag else { return }
            read({ [files, url, server] in try await files.downloadLink(for: url, expected: server, expires: seconds) }) {
                $0.browser?.services.clipboard.copyText($1.absoluteString)
            }
        }
    }

    func showDetails() {
        read({ [files, url, server] in try await files.metadata(for: url, expected: server) }) { $0.display($1) }
    }

    private func display(_ details: ObjectMetadata) {
        let alert = NSAlert()
        alert.messageText = url.lastPathComponent
        let text = NSTextView()
        text.isEditable = false
        text.isVerticallyResizable = true
        text.textContainer?.widthTracksTextView = true
        text.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        text.string = details.headers.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }.joined(separator: "\n")
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 420, height: 160))
        scroll.hasVerticalScroller = true
        text.frame.size = scroll.contentSize
        scroll.documentView = text
        alert.accessoryView = scroll
        alert.addButton(withTitle: String(localized: "Close"))
        alert.addButton(withTitle: String(localized: "Version History…"))
        present(alert) { [weak self] reply in
            guard reply == .alertSecondButtonReturn, let self else { return }
            read({ [files, url, server] in try await files.revisions(for: url, expected: server) }) {
                $0.chooseVersion($1, expected: details)
            }
        }
    }

    private func chooseVersion(_ revisions: [ObjectRevision], expected: ObjectMetadata) {
        let alert = NSAlert()
        alert.messageText = url.lastPathComponent
        let previous = revisions.filter { !$0.isLatest && $0.id != "null" }
        guard !previous.isEmpty else {
            alert.informativeText = String(localized: "No previous versions are available.")
            alert.addButton(withTitle: String(localized: "Close"))
            return present(alert) { _ in }
        }
        let picker = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 420, height: 28))
        picker.setAccessibilityLabel(String(localized: "Version"))
        for revision in previous {
            let item = NSMenuItem(title: "\(revision.modified.formatted()) · \(Format.bytes(revision.size)) · \(revision.id)",
                                  action: nil, keyEquivalent: "")
            picker.menu?.addItem(item)
        }
        picker.selectItem(at: 0)
        alert.accessoryView = picker
        alert.informativeText = String(localized: "Restore the selected version as the current object?")
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.addButton(withTitle: String(localized: "Restore Version"))
        present(alert) { [weak self] reply in
            guard reply == .alertSecondButtonReturn, let self, previous.indices.contains(picker.indexOfSelectedItem) else { return }
            let revision = previous[picker.indexOfSelectedItem]
            read({ [files, url, server] in try await files.restore(revision, at: url, server: server, expected: expected) }) { owner, _ in
                owner.browser?.refresh()
            }
        }
    }
}
