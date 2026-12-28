import AppKit
import StrataSupport
import UniformTypeIdentifiers
import VisionKit

/// Displays a still image as soon as it decodes. Recognition is optional and belongs to this view.
package final class LiveTextImagePreview: PreviewView, ImageAnalysisOverlayViewDelegate {
    typealias Recognize = @MainActor (CGImage) async throws -> ImageAnalysis?
    let viewport = ImageViewport()
    private var imageView: NSImageView { viewport.imageView }
    private var document: StillImageReader?
    package var markupPreview: MarkupPreview? {
        document.map { MarkupPreview(stamp: $0.stamp, image: $0.overview) }
    }
    private(set) var detailRequest: Task<Void, Never>?
    package var canZoom: Bool { imageView.image != nil }
    package func zoom(larger: Bool) { viewport.step(larger: larger) }
    private var imageRect: CGRect = .zero
    let overlay = ImageAnalysisOverlayView()
    private(set) var recognition: Task<Void, Never>?

    package static func supports(_ type: UTType?) -> Bool {
        StillImageReader.supports(type)
    }

    typealias Prepare = @Sendable (URL) async throws -> Void

    package convenience init(url: URL, analyzer: ImageAnalyzer, prepare: @escaping @Sendable (URL) async throws -> Void = { _ in },
                             fallback: (() -> Void)? = nil) {
        self.init(url: url, prepare: prepare, fallback: fallback) { image in
            guard ImageAnalyzer.isSupported else { throw PreviewError.unsupported }
            let analysis = try await analyzer.analyze(image, orientation: .up, configuration: .init(.text))
            return analysis.hasResults(for: .text) ? analysis : nil
        }
    }

    init(url: URL, prepare: @escaping Prepare = { _ in }, fallback: (() -> Void)?, recognize: @escaping Recognize) {
        super.init(frame: .zero)
        self.fallback = fallback
        footer.collapse(true)
        imageView.setAccessibilityLabel(url.lastPathComponent)
        let fit = NSButton(title: String(localized: "Fit to Window"), target: self, action: #selector(fitImage))
        let actual = NSButton(title: String(localized: "Actual Size"), target: self, action: #selector(actualSize))
        let smaller = zoomButton(symbol: "minus.magnifyingglass", label: String(localized: "Zoom Out"), action: #selector(zoomOut))
        let larger = zoomButton(symbol: "plus.magnifyingglass", label: String(localized: "Zoom In"), action: #selector(zoomIn))
        let controls = NSStackView(views: [smaller, larger, fit, actual])
        controls.spacing = 4
        for button in controls.arrangedSubviews.compactMap({ $0 as? NSButton }) { button.controlSize = .small; button.bezelStyle = .accessoryBarAction }
        viewport.translatesAutoresizingMaskIntoConstraints = false
        controls.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(viewport)
        contentView.addSubview(controls)
        NSLayoutConstraint.activate([
            viewport.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            viewport.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            viewport.topAnchor.constraint(equalTo: contentView.topAnchor),
            viewport.bottomAnchor.constraint(equalTo: controls.topAnchor, constant: -4),
            controls.centerXAnchor.constraint(equalTo: contentView.centerXAnchor),
            controls.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -4),
        ])
        viewport.onViewportChanged = { [weak self] in self?.viewportChanged() }

        // Keep native Live Text controls at their normal size even when the image is highly magnified.
        overlay.delegate = self
        overlay.preferredInteractionTypes = [.textSelection, .dataDetectors]
        overlay.frame = viewport.bounds
        overlay.autoresizingMask = [.width, .height]
        viewport.addSubview(overlay)

        load({
            try await prepare(url)
            try Task.checkCancellation()
            return try await StillImageReader.read(url)
        }) { [weak self] bitmap in
            self?.display(bitmap, recognize: recognize)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { return nil }

    private func zoomButton(symbol: String, label: String, action: Selector) -> NSButton {
        let button = NSButton(title: label, target: self, action: action)
        if let image = NSImage(systemSymbolName: symbol, accessibilityDescription: label) {
            button.image = image
            button.imagePosition = .imageOnly
        }
        button.toolTip = label
        button.setAccessibilityLabel(label)
        return button
    }

    @objc private func zoomIn() { zoom(larger: true) }
    @objc private func zoomOut() { zoom(larger: false) }
    @objc private func fitImage() { viewport.fit() }
    @objc private func actualSize() { viewport.actualSize() }

    private func display(_ document: StillImageReader, recognize: @escaping Recognize) {
        self.document = document
        let bitmap = document.overview
        recognition = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let result = try? await recognize(bitmap)
            guard !Task.isCancelled, let self else { return }
            recognition = nil
            overlay.analysis = result
        }
        viewport.show(bitmap, pixelSize: document.pixelSize)
        loadVisibleDetail()
    }

    package func contentsRect(for overlayView: ImageAnalysisOverlayView) -> CGRect { imageRect }

    package override func layout() {
        super.layout()
        viewportChanged()
    }

    private func viewportChanged() {
        loadVisibleDetail()
        if overlay.frame != viewport.bounds { overlay.frame = viewport.bounds }
        let bounds = overlay.bounds
        guard bounds.width > 0, bounds.height > 0, canZoom else { return }
        let image = overlay.convert(imageView.bounds, from: imageView)
        let y = overlay.isFlipped ? image.minY - bounds.minY : bounds.maxY - image.maxY
        let rect = CGRect(x: (image.minX - bounds.minX) / bounds.width, y: y / bounds.height,
                          width: image.width / bounds.width, height: image.height / bounds.height)
        if imageRect != rect {
            imageRect = rect
            overlay.setContentsRectNeedsUpdate()
        }
    }

    private func loadVisibleDetail() {
        guard let document, document.hasMoreDetail, detailRequest == nil, canZoom, !viewport.fitsWindow,
              viewport.magnification * viewport.screenScale > CGFloat(document.overview.width) / document.pixelSize.width else { return }
        detailRequest = Task { [weak self] in
            let bitmap = try? await document.original()
            guard !Task.isCancelled, let self else { return }
            detailRequest = nil
            self.document = nil
            if let bitmap {
                viewport.show(bitmap, pixelSize: document.pixelSize)
            } else {
                fallback?()
            }
        }
    }

    package var hasFocusedTextSelection: Bool {
        guard let focused = window?.firstResponder as? NSView, focused.isDescendant(of: self) else { return false }
        return overlay.hasActiveTextSelection
    }

    package var selectedText: String? { hasFocusedTextSelection ? overlay.selectedText : nil }

    isolated deinit { recognition?.cancel(); detailRequest?.cancel() }

    package override func stop() {
        super.stop()
        document = nil
        detailRequest?.cancel()
        detailRequest = nil
        recognition?.cancel()
        recognition = nil
        overlay.analysis = nil
        imageView.image = nil
    }
}
