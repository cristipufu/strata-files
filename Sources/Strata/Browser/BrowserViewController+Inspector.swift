import AppKit

extension BrowserViewController {
    struct InspectorTarget {
        private weak var browser: BrowserViewController?
        private let revision: Int
        private let mode: BrowserViewMode
        private let urls: [URL]

        init(browser: BrowserViewController, urls: [URL]) {
            self.browser = browser
            revision = browser.navigationRevision
            mode = browser.effectiveMode
            self.urls = urls
        }

        func matches(_ browser: BrowserViewController) -> Bool {
            self.browser === browser && revision == browser.navigationRevision && mode == browser.effectiveMode
                && urls == browser.selectedURLs
        }
    }

    struct SizeCalculation {
        let target: InspectorTarget
        let folderKeys: Set<String>

        func perform(in browser: BrowserViewController) {
            guard target.matches(browser), !browser.services.index.isOn else { return }
            let selected = browser.selectedEntries
            let current = selected.isEmpty ? [browser.currentFolderEntry()].compactMap { $0 } : selected
            for entry in current where folderKeys.contains(entry.url.fileViewKey) && browser.canCalculateSize(entry) {
                _ = browser.folderSize(entry.url, request: true, askedBy: .calculateSize)
            }
            browser.delegate?.browserContentDidChange(browser)
        }
    }

    private func canCalculateSize(_ entry: FileEntry) -> Bool {
        canMeasure(entry, requiresWalk: true) && !ArchiveCache.contains(entry.url)
            && FolderSizer.cached(entry.url, asked: true) == nil && !sizer.isAskedFor(entry.url)
    }

    func sizeCalculation(for entries: [FileEntry]) -> SizeCalculation? {
        guard !services.index.isOn else { return nil }
        let folders = entries.filter(canCalculateSize)
        guard !folders.isEmpty else { return nil }
        return SizeCalculation(target: InspectorTarget(browser: self, urls: selectedURLs), folderKeys: Set(folders.map { $0.url.fileViewKey }))
    }

    var contextSizeCalculation: SizeCalculation? {
        guard !services.index.isOn else { return nil }
        let selection = selectedEntries
        if !selection.isEmpty { return sizeCalculation(for: selection) }
        guard let folder = currentFolderEntry(), folder.url.fileViewKey == targetDirectory?.fileViewKey else { return nil }
        return sizeCalculation(for: [folder])
    }

    @objc func calculateSize(_ sender: Any?) {
        guard let calculation = (sender as? NSMenuItem)?.representedObject as? SizeCalculation else { return }
        calculation.perform(in: self)
    }

    func canGetInfo(_ represented: Any?) -> Bool {
        if let represented {
            guard let target = represented as? InspectorTarget, target.matches(self) else { return false }
        }
        return PaneCommandAvailability.answer(for: StrataCommand.getInfo.action, represented: nil, in: self).isEnabled
    }

    @objc func getInfo(_ sender: Any?) {
        guard canGetInfo((sender as? NSMenuItem)?.representedObject) else { return }
        delegate?.browserShowInspector(self)
    }
}
