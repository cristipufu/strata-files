import AppKit
import Quartz

extension BrowserViewController {
    @objc func toggleQuickLook(_ sender: Any?) {
        guard !inlineRename.isEditing else { return }
        if let panel = services.windows.visibleSystemPreview() {
            panel.orderOut(nil)
            return
        }
        if services.previews.isOpen {
            services.previews.close()
            return
        }
        let entries = selectedEntries
        guard !entries.isEmpty else { return }
        if let entry = strataPreviewItem(in: entries) {
            fetches.cancelAction()
            services.previews.show(entry, from: self)
        } else {
            openSystemQuickLook(for: entries)
        }
    }

    @objc func previewWithMacOS(_ sender: Any?) {
        guard !inlineRename.isEditing, !selectedEntries.isEmpty else { return }
        if services.previews.isOpen { services.previews.close() }
        openSystemQuickLook(for: selectedEntries, explicitlyRequested: true)
    }

    private func strataPreviewItem(in entries: [FileEntry]) -> FileEntry? {
        !preferences.useSystemQuickLook && entries.count == 1 ? entries.first : nil
    }

    private func openSystemQuickLook(for entries: [FileEntry], explicitlyRequested: Bool = false) {
        let selectedKeys = Set(entries.map { Self.key($0.url) })
        let source = viewIfLoaded?.window
        let hadWindow = source != nil
        fetches.afterFetching(Self.quickLookItems(entries)) { [weak self, weak source] in
            guard let self, !hadWindow || canPresentSystemPreview(from: source) else { return }
            let current = selectedEntries
            guard Set(current.map { Self.key($0.url) }) == selectedKeys,
                  explicitlyRequested || strataPreviewItem(in: current) == nil,
                  !services.previews.isOpen, services.windows.visibleSystemPreview() == nil else { return }
            _ = services.windows.openSystemPreview(focusView)
        }
    }

    // The native panel takes its data source from the responder chain when it opens, including after a download.
    private func canPresentSystemPreview(from window: NSWindow?) -> Bool {
        guard let window, window === viewIfLoaded?.window, window.isVisible,
              window.isKeyWindow || window.isMainWindow else { return false }
        guard let owner = window.windowController as? BrowserWindowController else { return true }
        return owner.browser === self
    }

    var controlledSystemPreview: QLPreviewPanel? {
        guard let panel = services.windows.visibleSystemPreview(), panel.dataSource === self else { return nil }
        return panel
    }

    // Quick Look calls these on the main thread; the SDK just doesn't annotate them.
    nonisolated override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }

    nonisolated override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            panel?.dataSource = self
            panel?.delegate = self
        }
    }

    nonisolated override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            guard let panel else { return }
            if panel.dataSource === self { panel.dataSource = nil }
            if panel.delegate === self { panel.delegate = nil }
        }
    }
}

// MARK: - The panel's items

extension BrowserViewController: QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        selectedURLs.count
    }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        let urls = selectedURLs
        return urls.indices.contains(index) ? (urls[index] as NSURL) : nil
    }

    func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        handlePreviewKey(event, in: panel)
    }

    func handlePreviewKey(_ event: NSEvent?, in previewWindow: NSWindow?) -> Bool {
        let browserWindow = viewIfLoaded?.window
        guard let event, event.type == .keyDown, !inlineRename.isEditing,
              browserWindow?.attachedSheet == nil, previewWindow?.attachedSheet == nil,
              !(browserWindow?.firstResponder is NSText),
              (previewWindow?.firstResponder as? NSText)?.isEditable != true else { return false }

        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if event.keyCode == KeyCode.space {
            return event.isARepeat && modifiers.subtracting(.capsLock).isEmpty
        }
        guard modifiers.isDisjoint(with: [.command, .control, .option, .shift]),
              let key = event.specialKey, [.leftArrow, .rightArrow, .downArrow, .upArrow].contains(key) else { return false }
        focusView.keyDown(with: event)
        return true
    }

    func previewPanel(_ panel: QLPreviewPanel!, sourceFrameOnScreenFor item: (any QLPreviewItem)!) -> NSRect {
        guard let url = (item as? NSURL) as URL? else { return .zero }
        return iconScreenRect(for: url) ?? .zero
    }

    func previewPanel(_ panel: QLPreviewPanel!, transitionImageFor item: (any QLPreviewItem)!,
                      contentRect: UnsafeMutablePointer<NSRect>!) -> Any! {
        guard let url = (item as? NSURL) as URL? else { return nil }
        guard let entry = selectedEntries.first(where: { Self.key($0.url) == Self.key(url) }) ?? node(for: url)?.entry else { return nil }
        // The thumbnail the row shows, so the zoom starts from what's on screen.
        let scale = view.window?.backingScaleFactor ?? 2
        if preferences.showIconPreviews, services.thumbnails.canThumbnail(entry),
           let thumbnail = services.thumbnails.cached(entry, size: NameCellView.iconSide, scale: scale) { return thumbnail.image }
        return services.thumbnails.icon(for: entry)
    }
}
