import AppKit

/// Coordinates are upright source pixels. The image and its Live Text overlay scroll and magnify together.
final class ImageViewport: NSScrollView {
    let imageView = NSImageView()
    private(set) var fitsWindow = true
    var onViewportChanged: (() -> Void)?
    struct Position: Equatable {
        let fit: Bool
        let relativeScale: CGFloat
        let center: CGPoint
    }

    var onNavigation: ((Position) -> Void)?
    var onImageReady: (() -> Void)?
    private var adjusting = false
    private var fitting = false

    private var fitScale: CGFloat? {
        let pixels = imageView.frame.size, viewport = contentView.frame.size
        guard pixels.width > 0, pixels.height > 0, viewport.width > 0, viewport.height > 0 else { return nil }
        let scale = min(viewport.width / pixels.width, viewport.height / pixels.height)
        return scale.isFinite && scale > 0 ? scale : nil
    }

    var position: Position? {
        guard imageView.image != nil, let fitScale, fitScale > 0 else { return nil }
        let visible = documentVisibleRect, pixels = imageView.frame.size
        return Position(fit: fitsWindow, relativeScale: magnification / fitScale,
                        center: CGPoint(x: min(1, max(0, visible.midX / pixels.width)),
                                        y: min(1, max(0, visible.midY / pixels.height))))
    }

    func follow(_ position: Position) {
        guard !adjusting, imageView.image != nil, let fitScale,
              position.relativeScale.isFinite, position.relativeScale > 0,
              (0...1).contains(position.center.x), (0...1).contains(position.center.y) else { return }
        adjusting = true
        defer { adjusting = false }
        fitsWindow = position.fit
        let size = imageView.frame.size
        let center = position.fit ? CGPoint(x: size.width / 2, y: size.height / 2)
            : CGPoint(x: position.center.x * size.width, y: position.center.y * size.height)
        apply(position.fit ? fitScale : position.relativeScale * fitScale, centeredAt: center)
        // Equal magnifications still need to follow a pan. Clamp each axis to this image's own edges.
        var bounds = contentView.bounds
        bounds.origin = CGPoint(x: center.x - bounds.width / 2, y: center.y - bounds.height / 2)
        let origin = contentView.constrainBoundsRect(bounds).origin
        if origin != contentView.bounds.origin { contentView.scroll(to: origin); reflectScrolledClipView(contentView) }
    }

    private func notifyNavigation() {
        guard !adjusting, let onNavigation, let position else { return }
        onNavigation(position)
    }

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
        guard pixelSize.width.isFinite, pixelSize.height.isFinite, pixelSize.width > 0, pixelSize.height > 0 else { return }
        adjusting = true
        imageView.frame.size = pixelSize
        imageView.image = NSImage(cgImage: bitmap, size: pixelSize)
        if fitsWindow { fitToBounds() }
        adjusting = false
        onImageReady?()
    }

    override func layout() {
        let wasAdjusting = adjusting
        adjusting = true
        super.layout()
        if fitsWindow { fitToBounds() }
        adjusting = wasAdjusting
    }

    func fit() {
        fitsWindow = true
        fitToBounds()
        notifyNavigation()
    }

    private func fitToBounds() {
        guard !fitting, let fitScale else { return }
        fitting = true
        defer { fitting = false }
        let pixels = imageView.frame.size
        apply(fitScale, centeredAt: CGPoint(x: pixels.width / 2, y: pixels.height / 2))
    }

    func actualSize() { zoom(to: 1 / screenScale) }

    func step(larger: Bool) { zoom(to: magnification * (larger ? 1.5 : 1 / 1.5)) }

    private func zoom(to scale: CGFloat) {
        fitsWindow = false
        let visible = documentVisibleRect
        apply(scale, centeredAt: CGPoint(x: visible.midX, y: visible.midY))
        notifyNavigation()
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
        if !fitsWindow { notifyNavigation() }
    }

    override func magnify(with event: NSEvent) {
        fitsWindow = false
        super.magnify(with: event)
        onViewportChanged?()
        notifyNavigation()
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
