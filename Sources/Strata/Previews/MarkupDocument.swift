import AppKit
import CoreText
import CNativeReaders
import StrataModel
import StrataSupport
import UniformTypeIdentifiers

package nonisolated struct MarkupAnnotation: Sendable {
    package static let pointLimit = 4096
    package static let strokeLimit = 256
    package let page: Int
    enum Content: Sendable { case ink([CGPoint]), label(String, CGPoint) }
    let content: Content
    let color: CGColor
    package static let red = CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)

    package init?(page: Int, points: [CGPoint], color: CGColor = red) {
        guard page >= 0, (2...Self.pointLimit).contains(points.count),
              points.allSatisfy({ (0...1).contains($0.x) && (0...1).contains($0.y) }) else { return nil }
        self.page = page
        content = .ink(points)
        self.color = color
    }

    package init?(page: Int, text: String, at point: CGPoint, color: CGColor = red) {
        guard page >= 0, (0...1).contains(point.x), (0...1).contains(point.y),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.utf16.count <= 256,
              !text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        self.page = page
        content = .label(text, point)
        self.color = color
    }

    package func draw(in context: CGContext, rect: CGRect) {
        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: rect)
        switch content {
        case .ink(let points):
            context.setStrokeColor(color)
            context.setLineCap(.round)
            context.setLineJoin(.round)
            context.setLineWidth(min(rect.width, rect.height) * 0.006)
            context.addLines(between: points.map { CGPoint(x: rect.minX + $0.x * rect.width, y: rect.minY + $0.y * rect.height) })
            context.strokePath()
        case .label(let text, let point):
            let size = min(rect.width, rect.height) * 0.045
            guard size.isFinite, size > 0 else { return }
            let font = CTFontCreateWithName("Helvetica" as CFString, size, nil)
            let line = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])
            context.textMatrix = .identity
            context.textPosition = CGPoint(x: rect.minX + point.x * rect.width, y: rect.minY + point.y * rect.height)
            CTLineDraw(CTLineCreateWithAttributedString(line), context)
        }
    }
}

/// Keeps one verified snapshot for the editing session. Every PDF export starts from that snapshot.
package nonisolated struct MarkupDocument: Sendable {
    private enum Contents: Sendable { case image(CGImage), pdf(Data) }
    private let contents: Contents
    package let source: FileReadSource
    package let pages: Int
    package var fileExtension: String { switch contents { case .image: "png"; case .pdf: "pdf" } }
    private static let byteLimit = 64 << 20

    package static func supports(_ type: UTType?) -> Bool {
        type?.conforms(to: .pdf) == true || StillImageReader.supports(type)
    }

    @concurrent package static func open(_ url: URL, type: UTType) async throws -> Self {
        guard supports(type), let source = await FileReadSource.opening(url),
              source.size > 0, source.size <= byteLimit else { throw PreviewError.unsupported }
        let bytes = try await source.read { file in
            try DatalessFile.withoutMaterializing {
                guard let data = try FileRead.chunk(file, upToCount: Int(source.size)), data.count == source.size
                else { throw CocoaError(.fileReadCorruptFile) }
                return data
            }
        }
        try Task.checkCancellation()
        if type.conforms(to: .pdf) {
            let pdf = try STPDFReader.open(bytes)
            guard pdf.allowsMarkup, (1...2048).contains(pdf.pageCount) else { throw PreviewError.unsupported }
            return Self(contents: .pdf(bytes), source: source, pages: pdf.pageCount)
        }
        let reader = try STImageReader.open(bytes, byteLimit: UInt(byteLimit), pixelLimit: 32_000_000, frameLimit: 1)
        guard StillImageReader.supports(UTType(reader.metadata.typeIdentifier)) else { throw PreviewError.unsupported }
        return try Self(contents: .image(reader.original().image), source: source, pages: 1)
    }

    @concurrent package func image(on page: Int) async throws -> CGImage {
        guard (0..<pages).contains(page) else { throw PreviewError.unsupported }
        try Task.checkCancellation()
        switch contents {
        case .image(let image): return image
        case .pdf(let data): return try STPDFReader.open(data).image(forPage: UInt(page)).image
        }
    }

    @concurrent package func render(_ strokes: [MarkupAnnotation]) async throws -> Data {
        guard !strokes.isEmpty, strokes.count <= MarkupAnnotation.strokeLimit,
              strokes.allSatisfy({ $0.page < pages }) else { throw PreviewError.unsupported }
        try Task.checkCancellation()
        switch contents {
        case .pdf(let data):
            let pdf = try STPDFReader.open(data)
            for stroke in strokes {
                try Task.checkCancellation()
                switch stroke.content {
                case .ink(let points):
                    try pdf.addInk(points.map { NSValue(point: $0) }, page: UInt(stroke.page), color: stroke.color)
                case .label(let text, let point):
                    try pdf.addText(text, at: point, page: UInt(stroke.page), color: stroke.color)
                }
            }
            return try pdf.editedData()
        case .image(let image):
            guard let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                          bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw CocoaError(.fileWriteUnknown) }
            let rect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
            context.draw(image, in: rect)
            for stroke in strokes { try Task.checkCancellation(); stroke.draw(in: context, rect: rect) }
            guard let result = context.makeImage() else { throw CocoaError(.fileWriteUnknown) }
            return try STDecodedImage(image: result).encoded(jpeg: false, maximumBytes: 128 << 20)
        }
    }
}
