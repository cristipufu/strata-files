import AppKit

/// Take the snapshot together on the main actor. Only values travel to the worker that filters and encodes the reply.
nonisolated struct ScriptedBrowser: Sendable {
    struct Side: Sendable {
        let folder: URL?
        let selection: [URL]

        @MainActor init(_ pane: Pane) {
            let browser = pane.browser
            folder = browser.loadError == nil ? pane.displayedFolder : nil
            selection = pane.waiting == nil && !browser.isLoadingFolder && browser.loadError == nil ? browser.selectedURLs : []
        }

        func record(copies: CopyProviders) -> NSAppleEventDescriptor {
            let record = NSAppleEventDescriptor.record()
            let paths = NSAppleEventDescriptor.list()
            let displayed = folder.flatMap { localPath($0, copies: copies) }
            if folder == nil || displayed != nil {
                for url in selection {
                    if let path = localPath(url, copies: copies) { paths.insert(path, at: 0) }
                }
            }
            record.setDescriptor(displayed ?? missing, forKeyword: BrowserScript.code("FlPa"))
            record.setDescriptor(paths, forKeyword: BrowserScript.code("SlPs"))
            return record
        }

        private func localPath(_ url: URL, copies: CopyProviders) -> NSAppleEventDescriptor? {
            guard url.isFileURL, !ReadOnlyCopies.contains(url, copies: copies) else { return nil }
            return NSAppleEventDescriptor(string: PathSpelling.short(url))
        }
    }

    private let number: Int32
    private let title: String
    private let bounds: [CGFloat]?
    private let minimized: Bool
    private let activeIndex: Int32
    private let sides: [Side]

    @MainActor init?(_ owner: BrowserWindowController, primaryScreenTop: CGFloat?) {
        guard !owner.isClosed, let window = owner.window,
              let active = owner.panes.firstIndex(where: { $0 === owner.pane }) else { return nil }
        number = Int32(clamping: window.windowNumber)
        title = window.title
        let frame = window.frame
        // AppleScript measures down from the primary display, even for a window on another display.
        bounds = primaryScreenTop.map { top in [frame.minX, top - frame.maxY, frame.maxX, top - frame.minY] }
        minimized = window.isMiniaturized
        activeIndex = Int32(active + 1)
        sides = owner.panes.map(Side.init)
    }

    private static var missing: NSAppleEventDescriptor { NSAppleEventDescriptor(typeCode: BrowserScript.code("msng")) }

    @concurrent static func locations(_ paths: [URL], action: ExternalLocation.Action,
                                     copies: CopyProviders) async throws -> [ExternalLocation] {
        try await ExternalLocation.read(paths, action: action) { url in
            guard !ReadOnlyCopies.contains(url, copies: copies) else { return false }
            // Revealing a symbolic link selects the link itself, even if its target is gone.
            let destination = action == .reveal ? url.deletingLastPathComponent() : url
            guard !ReadOnlyCopies.contains(destination.resolvingSymlinksInPath(), copies: copies) else { return false }
            return action != .reveal || FileIdentity.read(url.path) != nil
        }
    }

    @concurrent static func front(_ side: Side?, copies: CopyProviders) async -> sending NSAppleEventDescriptor {
        side?.record(copies: copies) ?? missing
    }

    @concurrent static func windows(_ windows: [ScriptedBrowser], copies: CopyProviders) async -> sending NSAppleEventDescriptor {
        let list = NSAppleEventDescriptor.list()
        for window in windows { list.insert(window.record(copies: copies), at: 0) }
        return list
    }

    private func record(copies: CopyProviders) -> NSAppleEventDescriptor {
        let record = NSAppleEventDescriptor.record()
        let panes = NSAppleEventDescriptor.list()
        for side in sides { panes.insert(side.record(copies: copies), at: 0) }
        record.setDescriptor(NSAppleEventDescriptor(int32: number), forKeyword: BrowserScript.code("WnID"))
        record.setDescriptor(NSAppleEventDescriptor(string: title), forKeyword: BrowserScript.code("pnam"))
        record.setDescriptor(boundsDescriptor, forKeyword: BrowserScript.code("pbnd"))
        record.setDescriptor(NSAppleEventDescriptor(boolean: minimized), forKeyword: BrowserScript.code("pmnd"))
        record.setDescriptor(NSAppleEventDescriptor(int32: activeIndex), forKeyword: BrowserScript.code("AcIx"))
        record.setDescriptor(panes, forKeyword: BrowserScript.code("PnLs"))
        return record
    }

    private var boundsDescriptor: NSAppleEventDescriptor {
        guard let bounds else { return Self.missing }
        let list = NSAppleEventDescriptor.list()
        for edge in bounds {
            guard let point = Int32(exactly: edge.rounded()) else { return Self.missing }
            list.insert(NSAppleEventDescriptor(int32: point), at: 0)
        }
        return list
    }
}
