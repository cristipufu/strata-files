import AppKit
import CoreText

package nonisolated struct MarkupAnnotation: Sendable, Equatable {
    package enum Kind: String, CaseIterable, Sendable {
        case draw, line, arrow, rectangle, ellipse, text, redact, pixelate
        package var isMask: Bool { self == .redact || self == .pixelate }
        package var canFill: Bool { self == .rectangle || self == .ellipse }
    }

    package static let pointLimit = 4096
    package static let strokeLimit = 256
    package static let red = CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)
    package let page: Int
    package let kind: Kind
    package var points: [CGPoint]
    package var color: CGColor
    package var fill: CGColor?
    package var width: CGFloat = 0.006
    package var text = ""
    package var fontName = "Helvetica"
    package var fontSize: CGFloat = 0.045
    package var textTurns = 0

    package init?(page: Int, points: [CGPoint], color: CGColor = red, kind: Kind = .draw) {
        self.page = page
        self.kind = kind
        self.points = points
        self.color = color
        guard isValid else { return nil }
    }

    package init?(page: Int, text: String, at point: CGPoint, color: CGColor = red) {
        self.page = page
        kind = .text
        points = [point]
        self.color = color
        self.text = text
        guard isValid else { return nil }
    }

    package var isValid: Bool {
        guard page >= 0, (1...Self.pointLimit).contains(points.count),
              points.allSatisfy({ (0...1).contains($0.x) && (0...1).contains($0.y) }),
              (0.0001...0.1).contains(width) else { return false }
        switch kind {
        case .text:
            return points.count == 1 && (0...3).contains(textTurns) && (0.003...0.5).contains(fontSize)
                && !fontName.isEmpty && fontName.utf8.count <= 256 && text.utf16.count <= 256
                && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        case .draw: return points.count >= 2
        case .line, .arrow: return points.count == 2 && points[0] != points[1]
        default: return points.count == 2 && points[0].x != points[1].x && points[0].y != points[1].y
        }
    }

    package func position(_ p: CGPoint, in rect: CGRect) -> CGPoint {
        CGPoint(x: rect.minX + p.x * rect.width, y: rect.minY + p.y * rect.height)
    }

    package var extent: CGRect {
        points.reduce(CGRect.null) { $0.union(CGRect(origin: $1, size: .zero)) }
    }

    package func bounds(in rect: CGRect) -> CGRect {
        let start = position(points[0], in: rect)
        if kind == .text {
            let line = textLine(in: rect)
            let size = fontSize * min(rect.width, rect.height)
            let box = CGRect(x: 0, y: 0, width: CTLineGetTypographicBounds(line, nil, nil, nil), height: size * 1.25)
            return box.applying(CGAffineTransform(translationX: start.x, y: start.y).rotated(by: textAngle))
        }
        let box = extent
        return CGRect(origin: position(box.origin, in: rect), size: CGSize(width: box.width * rect.width, height: box.height * rect.height))
    }

    private var textAngle: CGFloat { -CGFloat(textTurns) * .pi / 2 }

    private func textLine(in rect: CGRect) -> CTLine {
        let size = min(rect.width, rect.height) * fontSize
        let font = CTFontCreateWithName(fontName as CFString, size, nil)
        let string = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])
        return CTLineCreateWithAttributedString(string)
    }

    package func path(in rect: CGRect) -> CGPath {
        let path = CGMutablePath()
        switch kind {
        case .ellipse: path.addEllipse(in: bounds(in: rect))
        case .rectangle, .text, .redact, .pixelate: path.addRect(bounds(in: rect))
        case .line, .arrow, .draw:
            let vertices = points.map { position($0, in: rect) }
            path.addLines(between: vertices)
            if kind == .arrow {
                let a = vertices[0], b = vertices[1]
                let angle = atan2(a.y - b.y, a.x - b.x)
                let length = min(hypot(a.x - b.x, a.y - b.y) * 0.45, min(rect.width, rect.height) * max(0.026, width * 5))
                for direction in [angle - 0.48, angle + 0.48] {
                    path.move(to: b)
                    path.addLine(to: CGPoint(x: b.x + length * cos(direction), y: b.y + length * sin(direction)))
                }
            }
        }
        return path
    }

    package func draw(in context: CGContext, rect: CGRect) {
        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: rect)
        let unit = min(rect.width, rect.height)
        if kind == .text {
            let start = position(points[0], in: rect)
            context.translateBy(x: start.x, y: start.y)
            context.rotate(by: textAngle)
            context.textMatrix = .identity
            context.textPosition = CGPoint(x: 0, y: unit * fontSize * 0.25)
            CTLineDraw(textLine(in: rect), context)
        } else if kind.isMask {
            context.setFillColor(CGColor.black)
            context.fill(bounds(in: rect))
        } else {
            context.setStrokeColor(color)
            context.setLineCap(.round)
            context.setLineJoin(.round)
            context.setLineWidth(unit * width)
            context.addPath(path(in: rect))
            if kind.canFill, let fill {
                context.setFillColor(fill)
                context.drawPath(using: .fillStroke)
            } else { context.strokePath() }
        }
    }
}

package nonisolated struct MarkupSheet: Equatable, Sendable {
    package var items: [MarkupAnnotation] = []
    package var turns = 0
    package init() {}

    package mutating func rotate(clockwise: Bool) {
        let step = clockwise ? 1 : 3
        turns = (turns + step) % 4
        for i in items.indices {
            items[i].points = items[i].points.map { clockwise ? CGPoint(x: $0.y, y: 1 - $0.x) : CGPoint(x: 1 - $0.y, y: $0.x) }
            if items[i].kind == .text { items[i].textTurns = (items[i].textTurns + step) % 4 }
        }
    }

    package func size(_ input: CGSize) -> CGSize {
        turns.isMultiple(of: 2) ? input : CGSize(width: input.height, height: input.width)
    }

    package func drawImage(_ image: CGImage, in context: CGContext, rect: CGRect) {
        context.saveGState()
        context.translateBy(x: rect.midX, y: rect.midY)
        context.rotate(by: -CGFloat(turns) * .pi / 2)
        let size = size(rect.size)
        context.draw(image, in: CGRect(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height))
        context.restoreGState()
    }
}
