import AppKit

/// macOS Services (the app menu and the context menu's Services, as in Finder) get the selected files.
extension BrowserViewController: NSServicesMenuRequestor {
    /// Only the selection, never the folder in its place: a refresh can empty the selection while the menu is open.
    /// Nothing from a copy (an archive, a container or a server): a service would get Strata's cache path or a
    /// placeholder instead of the real item.
    var serviceURLs: [URL] {
        let selected = selectedURLs
        return selected.contains(where: isReadOnlyCopy) ? [] : selected
    }

    override func validRequestor(forSendType sendType: NSPasteboard.PasteboardType?,
                                 returnType: NSPasteboard.PasteboardType?) -> Any? {
        if sendType == .fileURL, returnType == nil, !serviceURLs.isEmpty { return self }
        return super.validRequestor(forSendType: sendType, returnType: returnType)
    }

    func writeSelection(to pboard: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool {
        let urls = serviceURLs
        guard types.contains(.fileURL), !urls.isEmpty else { return false }
        pboard.clearContents()
        return pboard.writeObjects(urls as [NSURL])
    }
}
