import AppKit
import Quartz
import UniformTypeIdentifiers

/// Owns one native Quick Look view per window lifetime. Quick Look closes itself with the window and cannot accept
/// another item afterward; delayed selection updates and rich-preview fallbacks must not restart that closed view.
package final class QuickLookPreviewView: NSView {
    /// Quick Look's text renderer, and the web pages it makes of Word documents and web archives, hold the whole
    /// document in this process, at several times its size (a 100 MB text file: 543 MB at its peak, 429 MB kept, on
    /// macOS 26). Those documents are shown up to this size, which costs about 150 MB kept for plain text and 290 MB
    /// for RTF, up to about 400 MB at the peak (interpolated from 1, 20 and 100 MB files); what Quick Look renders in
    /// another process, or streams, has no limit.
    package nonisolated static let inProcessByteLimit: Int64 = 32 << 20

    private let style: QLPreviewViewStyle
    private var preview: QLPreviewView?
    private var shown: (url: URL, size: Int64?, contentType: UTType?)?
    private weak var observedWindow: NSWindow?
    package private(set) var isClosed = false

    package init(frame: NSRect, style: QLPreviewViewStyle) {
        self.style = style
        super.init(frame: frame)
    }

    @available(*, unavailable)
    package required init?(coder: NSCoder) { return nil }

    package override func viewWillMove(toWindow newWindow: NSWindow?) {
        if observedWindow !== newWindow {
            close()
            preview?.removeFromSuperview()
            preview = nil
            NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: nil)
            observedWindow = nil
        }
        super.viewWillMove(toWindow: newWindow)
    }

    package override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window, observedWindow !== window else { return }
        observedWindow = window
        isClosed = false
        NotificationCenter.default.addObserver(self, selector: #selector(windowWillClose(_:)),
                                               name: NSWindow.willCloseNotification, object: window)
        if let shown { show(shown.url, size: shown.size, contentType: shown.contentType) }
    }

    @objc private func windowWillClose(_ notification: Notification) {
        // The native view owns its automatic close. Observe the window rather than overriding QLPreviewView.close:
        // its automatic close is not required to call that override.
        isClosed = true
    }

    package func close() {
        guard !isClosed else { return }
        isClosed = true
        preview?.close()
    }

    package var previewItem: (any QLPreviewItem)? { isClosed ? nil : preview?.previewItem }

    /// Whether Quick Look may show a file of this size and type in this process. A document it builds here whose
    /// size isn't known may be any size.
    package nonisolated static func canShow(size: Int64?, contentType: UTType?) -> Bool {
        guard buildsWholeDocumentHere(contentType) else { return true }
        guard let size else { return false }
        return size <= inProcessByteLimit
    }

    /// What Quick Look's text renderer takes (text, property lists, flat RTFD, OpenDocument text; a previewer an app
    /// adds may take some of it instead, on that Mac only) and the documents it makes a web page of here (Word
    /// documents, web archives). HTML and CSV it hands to WebKit, which reads them in its own process; pictures, movies
    /// and audio are drawn or streamed elsewhere. An RTFD package is shown at any size: a package's size isn't known
    /// without reading the disk, and refusing every one would guard only against a huge one.
    private nonisolated static func buildsWholeDocumentHere(_ type: UTType?) -> Bool {
        guard let type else { return true }
        if type.conforms(to: .image) || type.conforms(to: .audiovisualContent) { return false }
        if type.conforms(to: .text) { return !type.conforms(to: .html) && !type.conforms(to: .commaSeparatedText) }
        return wholeDocumentTypes.contains(where: type.conforms(to:))
    }

    private nonisolated static let wholeDocumentTypes: [UTType] = [.propertyList, .flatRTFD, .webArchive]
        + ["org.oasis-open.opendocument.text", "com.microsoft.word.doc", "org.openxmlformats.wordprocessingml.document"]
            .compactMap { UTType($0) }

    /// False, with nothing left on show, for a file `canShow` refuses; false too once the view has closed or has
    /// no window.
    @discardableResult
    package func show(_ url: URL, size: Int64?, contentType: UTType?) -> Bool {
        guard Self.canShow(size: size, contentType: contentType) else {
            clear()
            return false
        }
        guard !isClosed, window != nil else { return false }
        if preview == nil {
            guard let native = QLPreviewView(frame: bounds, style: style) else { return false }
            native.autoresizingMask = [.width, .height]
            native.shouldCloseWithWindow = true
            native.autostarts = false
            addSubview(native)
            preview = native
        }
        shown = (url, size, contentType)
        preview?.previewItem = url as NSURL
        return true
    }

    package func clear() {
        shown = nil
        guard !isClosed else { return }
        preview?.previewItem = nil
    }

    /// Quick Look reads the shown file again after it changed, unless its new size or type is one `canShow` refuses.
    @discardableResult
    package func refreshPreviewItem(size: Int64?, contentType: UTType?) -> Bool {
        guard let shown, Self.canShow(size: size, contentType: contentType) else {
            clear()
            return false
        }
        guard !isClosed, window != nil else { return false }
        self.shown = (shown.url, size, contentType)
        preview?.refreshPreviewItem()
        return true
    }
}
