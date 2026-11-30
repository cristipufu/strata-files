import AppKit
import StrataSupport
import UniformTypeIdentifiers
import VisionKit

/// Displays a still image as soon as it decodes. Recognition is optional and belongs to this view.
package final class LiveTextImagePreview: PreviewView {
    typealias Recognize = @MainActor (CGImage) async throws -> ImageAnalysis
    private let imageView = NSImageView()
    private let overlay = ImageAnalysisOverlayView()
    private(set) var recognition: Task<Void, Never>?

    package static func supports(_ type: UTType?) -> Bool {
        StillImageReader.supports(type) && ImageAnalyzer.isSupported
    }

    package convenience init(url: URL, analyzer: ImageAnalyzer, fallback: @escaping () -> Void) {
        self.init(url: url, fallback: fallback) { image in
            try await analyzer.analyze(image, orientation: .up, configuration: .init(.text))
        }
    }

    init(url: URL, fallback: @escaping () -> Void, recognize: @escaping Recognize) {
        super.init(frame: .zero)
        self.fallback = fallback
        footer.collapse(true)
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        imageView.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        imageView.setAccessibilityLabel(url.lastPathComponent)
        imageView.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(imageView)
        NSLayoutConstraint.activate(imageView.fillingConstraints(in: contentView))

        overlay.trackingImageView = imageView
        overlay.preferredInteractionTypes = [.textSelection, .dataDetectors]
        overlay.translatesAutoresizingMaskIntoConstraints = false
        imageView.addSubview(overlay)
        NSLayoutConstraint.activate(overlay.fillingConstraints(in: imageView))

        load({ try await StillImageReader.read(url) }) { [weak self] bitmap in
            self?.display(bitmap, recognize: recognize)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { return nil }

    private func display(_ bitmap: CGImage, recognize: @escaping Recognize) {
        recognition = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let result = try? await recognize(bitmap)
            guard !Task.isCancelled, let self else { return }
            recognition = nil
            if let result, result.hasResults(for: .text) { overlay.analysis = result }
        }
        imageView.image = NSImage(cgImage: bitmap, size: NSSize(width: bitmap.width, height: bitmap.height))
    }

    package var hasFocusedTextSelection: Bool {
        guard let focused = window?.firstResponder as? NSView, focused.isDescendant(of: self) else { return false }
        return overlay.hasActiveTextSelection
    }

    package var selectedText: String? { hasFocusedTextSelection ? overlay.selectedText : nil }

    isolated deinit { recognition?.cancel() }

    package override func stop() {
        super.stop()
        recognition?.cancel()
        recognition = nil
        overlay.analysis = nil
        imageView.image = nil
    }
}
