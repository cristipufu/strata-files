import AppKit
import VisionKit

/// Two independently loaded images share the visible center and magnification relative to each image's fitted size.
package final class ImageComparisonView: NSView {
    let left: LiveTextImagePreview
    let right: LiveTextImagePreview
    private var linkedPosition: ImageViewport.Position?
    private var previousSize = CGSize.zero

    package init(left leftURL: URL, right rightURL: URL, prepare: @escaping @Sendable (URL) async throws -> Void) {
        let analyzer = ImageAnalyzer()
        left = LiveTextImagePreview(url: leftURL, analyzer: analyzer, prepare: prepare)
        right = LiveTextImagePreview(url: rightURL, analyzer: analyzer, prepare: prepare)
        super.init(frame: .zero)
        let sameName = leftURL.lastPathComponent == rightURL.lastPathComponent
        let first = column(left, url: leftURL, includeFolder: sameName)
        let second = column(right, url: rightURL, includeFolder: sameName)
        let divider = NSBox()
        divider.boxType = .separator
        for child in [first, divider, second] {
            child.translatesAutoresizingMaskIntoConstraints = false
            addSubview(child)
            child.topAnchor.constraint(equalTo: topAnchor).isActive = true
            child.bottomAnchor.constraint(equalTo: bottomAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            first.leadingAnchor.constraint(equalTo: leadingAnchor), first.trailingAnchor.constraint(equalTo: divider.leadingAnchor),
            divider.widthAnchor.constraint(equalToConstant: 1), second.leadingAnchor.constraint(equalTo: divider.trailingAnchor),
            second.trailingAnchor.constraint(equalTo: trailingAnchor), first.widthAnchor.constraint(equalTo: second.widthAnchor),
        ])
        synchronizeNavigation(from: left.viewport, to: right.viewport)
        synchronizeNavigation(from: right.viewport, to: left.viewport)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { return nil }

    private func column(_ preview: LiveTextImagePreview, url: URL, includeFolder: Bool) -> NSView {
        let name = includeFolder ? url.deletingLastPathComponent().lastPathComponent + "/" + url.lastPathComponent : url.lastPathComponent
        let label = NSTextField(labelWithString: name)
        label.toolTip = url.path
        label.lineBreakMode = .byTruncatingMiddle
        label.alignment = .center
        let container = NSView()
        for view in [label, preview] { view.translatesAutoresizingMaskIntoConstraints = false; container.addSubview(view) }
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 8),
            label.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -8),
            label.topAnchor.constraint(equalTo: container.topAnchor, constant: 6),
            preview.topAnchor.constraint(equalTo: label.bottomAnchor, constant: 4),
            preview.leadingAnchor.constraint(equalTo: container.leadingAnchor), preview.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            preview.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        return container
    }

    private func synchronizeNavigation(from source: ImageViewport, to peer: ImageViewport) {
        source.onNavigation = { [weak self, weak peer] position in
            self?.linkedPosition = position
            peer?.follow(position)
        }
        source.onImageReady = { [weak self, weak source] in
            if let position = self?.linkedPosition { source?.follow(position) }
        }
    }

    package override func layout() {
        super.layout()
        guard previousSize != bounds.size else { return }
        previousSize = bounds.size
        if let linkedPosition { left.viewport.follow(linkedPosition); right.viewport.follow(linkedPosition) }
    }

    package var canZoom: Bool { left.canZoom || right.canZoom }
    package var selectedText: String? { left.selectedText ?? right.selectedText }

    package func zoom(larger: Bool) {
        let focusedRight = (window?.firstResponder as? NSView)?.isDescendant(of: right) == true
        let image = right.canZoom && (focusedRight || !left.canZoom) ? right : left
        if image.canZoom { image.zoom(larger: larger) }
    }

    package func stop() {
        for preview in [left, right] {
            preview.viewport.onNavigation = nil
            preview.viewport.onImageReady = nil
            preview.stop()
        }
        linkedPosition = nil
    }
}
