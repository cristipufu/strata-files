import AppKit

/// Coordinates are upright source pixels. The image and its Live Text overlay scroll and magnify together.
final class ImageViewport: NSScrollView {
    let imageView = NSImageView()
    private(set) var fitsWindow = true
    var onViewportChanged: (() -> Void)?
    private var fitting = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        contentView = CenteredImageClip()
        drawsBackground = false
        contentView.drawsBackground = false
        hasHorizontalScroller = true
        hasVerticalScroller = true
        scrollerStyle = .overlay
        autohidesScrollers = true
        allowsMagnification = true
        minMagnification = 1 / 131072
        maxMagnification = 32
        imageView.imageScaling = .scaleProportionallyUpOrDown
        documentView = imageView
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { return nil }

    var screenScale: CGFloat { window?.backingScaleFactor ?? 1 }

    func show(_ bitmap: CGImage, pixelSize: CGSize) {
        imageView.frame.size = pixelSize
        imageView.image = NSImage(cgImage: bitmap, size: pixelSize)
        if fitsWindow { fit() }
    }

    override func layout() {
        super.layout()
        if fitsWindow { fit() }
    }

    func fit() {
        let pixels = imageView.frame.size, viewport = contentView.frame.size
        guard !fitting, pixels.width > 0, pixels.height > 0, viewport.width > 0, viewport.height > 0 else { return }
        fitsWindow = true
        fitting = true
        defer { fitting = false }
        let scale = min(viewport.width / pixels.width, viewport.height / pixels.height)
        apply(scale, centeredAt: CGPoint(x: pixels.width / 2, y: pixels.height / 2))
    }

    func actualSize() { zoom(to: 1 / screenScale) }

    func step(larger: Bool) { zoom(to: magnification * (larger ? 1.5 : 1 / 1.5)) }

    private func zoom(to scale: CGFloat) {
        fitsWindow = false
        let visible = documentVisibleRect
        apply(scale, centeredAt: CGPoint(x: visible.midX, y: visible.midY))
    }

    private func apply(_ scale: CGFloat, centeredAt center: CGPoint) {
        let target = min(maxMagnification, max(minMagnification, scale))
        guard abs(target - magnification) > CGFloat.ulpOfOne * max(1, target) else { return }
        setMagnification(target, centeredAt: center)
        onViewportChanged?()
    }

    override func reflectScrolledClipView(_ clip: NSClipView) {
        super.reflectScrolledClipView(clip)
        onViewportChanged?()
    }

    override func magnify(with event: NSEvent) {
        fitsWindow = false
        super.magnify(with: event)
        onViewportChanged?()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        onViewportChanged?()
    }
}

private final class CenteredImageClip: NSClipView {
    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var bounds = super.constrainBoundsRect(proposedBounds)
        guard let frame = documentView?.frame else { return bounds }
        if bounds.width > frame.width { bounds.origin.x = frame.midX - bounds.width / 2 }
        if bounds.height > frame.height { bounds.origin.y = frame.midY - bounds.height / 2 }
        return bounds
    }
}
