import AppKit
import StrataPreviews

// Keep the full image in its own backing layer. Dragging a handle only invalidates the overlay.
final class MarkupBackground: NSView {
    var image: CGImage? { didSet { needsDisplay = true } }
    var turns = 0 { didSet { if turns != oldValue { needsDisplay = true } } }

    private var orientation: MarkupSheet {
        var sheet = MarkupSheet()
        sheet.turns = turns
        return sheet
    }

    var imageRect: CGRect {
        guard let image, bounds.width > 0, bounds.height > 0 else { return .zero }
        let size = orientation.size(CGSize(width: image.width, height: image.height))
        let scale = min(bounds.width / size.width, bounds.height / size.height)
        let w = size.width * scale, h = size.height * scale
        return CGRect(x: bounds.midX - w / 2, y: bounds.midY - h / 2, width: w, height: h)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let image, let context = NSGraphicsContext.current?.cgContext else { return }
        orientation.drawImage(image, in: context, rect: imageRect)
    }
}

final class MarkupCanvas: NSView {
    let background = MarkupBackground()
    override var acceptsFirstResponder: Bool { true }
    var image: CGImage? {
        get { background.image }
        set { background.image = newValue; cancelGesture() }
    }
    var sheet = MarkupSheet() { didSet { background.turns = sheet.turns; cancelGesture() } }
    var selected: Int? { didSet { needsDisplay = true } }
    var tool: MarkupAnnotation.Kind? { didSet { cancelGesture() } }
    var acceptsInput = false { didSet { if !acceptsInput { cancelGesture() } } }
    var makeItem: (([CGPoint]) -> MarkupAnnotation?)?
    var onSelection: ((Int?, Bool) -> Void)?
    var onCommit: ((Int?, MarkupAnnotation) -> Void)?
    var onDelete: (() -> Void)?

    private var start: CGPoint?
    private var handle: Int?
    private var points: [CGPoint] = []
    private var draft: MarkupAnnotation?

    var imageRect: CGRect { background.imageRect }

    private func handles(_ item: MarkupAnnotation, in rect: CGRect) -> [CGPoint] {
        if item.kind == .line || item.kind == .arrow { return item.points.map { item.position($0, in: rect) } }
        let box = item.bounds(in: rect)
        return [CGPoint(x: box.minX, y: box.minY), CGPoint(x: box.maxX, y: box.minY),
                CGPoint(x: box.maxX, y: box.maxY), CGPoint(x: box.minX, y: box.maxY)]
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let image, let context = NSGraphicsContext.current?.cgContext else { return }
        let rect = imageRect
        guard !rect.isEmpty else { return }
        var shown = sheet
        if let draft {
            if let selected, tool == nil { shown.items[selected] = draft }
            else { shown.items.append(draft) }
        }
        for item in shown.items where !item.kind.isMask { item.draw(in: context, rect: rect) }
        for item in shown.items where item.kind == .pixelate {
            drawMosaic(item, image: image, in: context, rect: rect)
        }
        for item in shown.items where item.kind == .redact { item.draw(in: context, rect: rect) }
        guard let selected, shown.items.indices.contains(selected) else { return }
        let item = shown.items[selected]
        context.setStrokeColor(NSColor.controlAccentColor.cgColor)
        context.setLineWidth(1)
        context.setLineDash(phase: 0, lengths: [4, 3])
        context.stroke(item.bounds(in: rect).insetBy(dx: -1, dy: -1))
        context.setLineDash(phase: 0, lengths: [])
        context.setFillColor(NSColor.white.cgColor)
        for point in handles(item, in: rect) {
            let square = CGRect(x: point.x - 4, y: point.y - 4, width: 8, height: 8)
            context.fillEllipse(in: square)
            context.strokeEllipse(in: square)
        }
    }

    private func drawMosaic(_ item: MarkupAnnotation, image: CGImage, in context: CGContext, rect: CGRect) {
        var original = item
        for _ in 0..<sheet.turns { original.points = original.points.map { CGPoint(x: 1 - $0.y, y: $0.x) } }
        let source = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let area = original.bounds(in: source).integral.intersection(source)
        item.draw(in: context, rect: rect)
        guard let mosaic = MarkupSheet.mosaic(image, area: area) else { return }
        context.saveGState()
        context.interpolationQuality = .none
        sheet.drawImage(mosaic, in: context, rect: item.bounds(in: rect))
        context.restoreGState()
    }

    func cancelGesture() {
        points.removeAll()
        start = nil
        draft = nil
        handle = nil
        needsDisplay = true
    }

    private func normalized(_ location: CGPoint) -> CGPoint {
        let rect = imageRect
        return CGPoint(x: min(1, max(0, (location.x - rect.minX) / rect.width)),
                       y: min(1, max(0, (location.y - rect.minY) / rect.height)))
    }

    func hit(_ location: CGPoint) -> Int? {
        let rect = imageRect
        return sheet.items.indices.reversed().first { i in
            let item = sheet.items[i]
            let path = item.path(in: rect)
            if (item.kind.isMask || item.kind == .text || item.fill != nil) && path.contains(location) { return true }
            let width = max(12, item.width * min(rect.width, rect.height))
            return path.copy(strokingWithWidth: width, lineCap: .round, lineJoin: .round, miterLimit: 1).contains(location)
        }
    }

    override func mouseDown(with event: NSEvent) {
        cancelGesture()
        guard acceptsInput, !imageRect.isEmpty else { return }
        window?.makeFirstResponder(self)
        let location = convert(event.locationInWindow, from: nil)
        let point = normalized(location)
        if let selected, tool == nil, sheet.items.indices.contains(selected),
           let index = handles(sheet.items[selected], in: imageRect).firstIndex(where: { hypot(location.x - $0.x, location.y - $0.y) <= 7 }) {
            handle = index
            start = point
            return
        }
        guard imageRect.contains(location) else { onSelection?(nil, false); return }
        if tool == nil || event.clickCount == 2 {
            let index = hit(location)
            onSelection?(index, event.clickCount == 2)
            if index != nil, event.clickCount == 1 { start = point }
        } else if tool == .text {
            if let item = makeItem?([point]) { onCommit?(nil, item) }
        } else {
            points = [point]
            start = point
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard acceptsInput, let start, !imageRect.isEmpty else { return }
        let point = normalized(convert(event.locationInWindow, from: nil))
        if tool != nil {
            if tool == .draw {
                if points.count < MarkupAnnotation.pointLimit, point != points.last { points.append(point) }
            } else { points = [start, point] }
            draft = makeItem?(points)
        } else if let selected, sheet.items.indices.contains(selected) {
            var item = sheet.items[selected]
            if let handle { resize(&item, handle: handle, point: point) }
            else { item.move(dx: point.x - start.x, dy: point.y - start.y) }
            draft = item.isValid ? item : nil
        }
        needsDisplay = true
    }

    private func resize(_ item: inout MarkupAnnotation, handle: Int, point: CGPoint) {
        if item.kind == .line || item.kind == .arrow { item.points[handle] = point; return }
        let corners = handles(item, in: imageRect)
        let anchor = normalized(corners[(handle + 2) % 4]), from = normalized(corners[handle])
        if item.kind == .text {
            let scale = hypot(point.x - anchor.x, point.y - anchor.y) / max(0.001, hypot(from.x - anchor.x, from.y - anchor.y))
            item.fontSize = min(0.5, max(0.003, item.fontSize * scale))
            return
        }
        func map(_ value: CGFloat, _ fixed: CGFloat, _ old: CGFloat, _ new: CGFloat) -> CGFloat {
            guard old != fixed else { return value }
            return min(1, max(0, fixed + (value - fixed) * (new - fixed) / (old - fixed)))
        }
        item.points = item.points.map {
            CGPoint(x: map($0.x, anchor.x, from.x, point.x), y: map($0.y, anchor.y, from.y, point.y))
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard start != nil else { return }
        mouseDragged(with: event)
        let completed = draft
        cancelGesture()
        if let completed { onCommit?(tool == nil ? selected : nil, completed) }
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 51 || event.keyCode == 117 { onDelete?() }
        else { super.keyDown(with: event) }
    }
}

extension MarkupAnnotation {
    mutating func move(dx: CGFloat, dy: CGFloat) {
        let box = extent
        let x = min(1 - box.maxX, max(-box.minX, dx)), y = min(1 - box.maxY, max(-box.minY, dy))
        points = points.map { CGPoint(x: min(1, max(0, $0.x + x)), y: min(1, max(0, $0.y + y))) }
    }
}
