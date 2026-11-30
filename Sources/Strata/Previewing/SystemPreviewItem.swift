import AppKit
import Quartz

/// The single item requested from inside a Strata preview. Keep extracted bytes until macOS releases the panel.
@MainActor final class SystemPreviewItem: NSObject, QLPreviewPanelDataSource {
    private final class Item {
        let url: URL
        let lease: PreviewArchiveLease?

        init(_ url: URL, lease: PreviewArchiveLease?) {
            self.url = url
            self.lease = lease
        }
    }

    private var item: Item?
    var url: URL? { item?.url }
    private weak var panel: QLPreviewPanel?

    func show(_ url: URL, retaining lease: PreviewArchiveLease?, from source: NSView, windows: BrowserWindows) {
        let requested = Item(url, lease: lease)
        item = requested
        if let panel, panel.dataSource === self, panel.isVisible {
            panel.reloadData()
        } else if !windows.openSystemPreview(source), item === requested {
            dismiss()
        }
    }

    func begin(_ panel: QLPreviewPanel) {
        guard url != nil else { return }
        self.panel = panel
        panel.dataSource = self
        panel.delegate = nil
    }

    func end(_ panel: QLPreviewPanel) {
        guard self.panel === panel else { return }
        self.panel = nil
        if panel.dataSource === self { panel.dataSource = nil }
        item = nil
    }

    func dismiss() {
        let controlled = panel.flatMap { $0.dataSource === self ? $0 : nil }
        if let panel { end(panel) }
        item = nil
        controlled?.orderOut(nil)
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { url == nil ? 0 : 1 }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        guard index == 0, let url else { return nil }
        return url as NSURL
    }
}
