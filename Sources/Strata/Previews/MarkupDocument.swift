import AppKit
import CNativeReaders
import StrataModel
import StrataSupport
import UniformTypeIdentifiers

package nonisolated struct MarkupPreview: Sendable {
    let stamp: FileReadSource.Stamp
    let image: CGImage
}

/// Every preview and export starts from the same verified snapshot, including after a cancelled save.
package nonisolated struct MarkupDocument: Sendable {
    private let bytes: Data
    private let type: UTType
    package let source: FileReadSource
    package let pages: Int
    package var isPDF: Bool { type.conforms(to: .pdf) }
    package var isJPEG: Bool { type.conforms(to: .jpeg) }
    private static let byteLimit = 64 << 20

    package static func supports(_ type: UTType?) -> Bool {
        type?.conforms(to: .pdf) == true || StillImageReader.supports(type)
    }

    private static func reader(_ bytes: Data) throws -> STImageReader {
        try STImageReader.open(bytes, byteLimit: UInt(byteLimit), pixelLimit: 32_000_000, frameLimit: 1)
    }

    @concurrent package static func open(_ url: URL, type: UTType) async throws -> Self {
        guard supports(type), let snapshot = try await FileSnapshot.read(url, limit: byteLimit) else { throw PreviewError.unsupported }
        let bytes = snapshot.bytes
        try Task.checkCancellation()
        if type.conforms(to: .pdf) {
            let pdf = try STPDFReader.open(bytes)
            guard pdf.allowsMarkup, (1...2048).contains(pdf.pageCount) else { throw PreviewError.unsupported }
            return Self(bytes: bytes, type: .pdf, source: snapshot.source, pages: pdf.pageCount)
        }
        let reader = try reader(bytes)
        guard let actual = UTType(reader.metadata.typeIdentifier), StillImageReader.supports(actual) else { throw PreviewError.unsupported }
        return Self(bytes: bytes, type: actual, source: snapshot.source, pages: 1)
    }

    @concurrent package func load(_ page: Int, preview: MarkupPreview? = nil) async throws -> (CGImage, MarkupSheet) {
        guard (0..<pages).contains(page) else { throw PreviewError.unsupported }
        try Task.checkCancellation()
        var sheet = MarkupSheet()
        if isPDF {
            let pdf = try STPDFReader.open(bytes)
            sheet.items = try pdf.takeMarkup(UInt(page)).map { try MarkupAnnotation($0, page: page) }
            return (try pdf.image(forPage: UInt(page)).image, sheet)
        }
        if let preview, preview.stamp == source.stamp {
            return (preview.image, sheet)
        }
        return (try Self.reader(bytes).thumbnail(maximumSide: 2400).image, sheet)
    }

    @concurrent package func image(on page: Int) async throws -> CGImage { try await load(page).0 }

    @concurrent package func render(_ strokes: [MarkupAnnotation]) async throws -> Data {
        guard !strokes.isEmpty else { throw PreviewError.unsupported }
        let edits = Dictionary(grouping: strokes, by: \.page).mapValues { items in
            var sheet = MarkupSheet()
            sheet.items = items
            return sheet
        }
        return try await render(edits, jpeg: false)
    }

    @concurrent package func render(_ edits: [Int: MarkupSheet], jpeg: Bool) async throws -> Data {
        guard !edits.isEmpty, edits.count <= pages, edits.allSatisfy({ page, sheet in
            (0..<pages).contains(page) && (0...3).contains(sheet.turns) && sheet.items.count <= MarkupAnnotation.strokeLimit
                && sheet.items.allSatisfy { $0.page == page && $0.isValid }
        }) else { throw PreviewError.unsupported }
        try Task.checkCancellation()
        if isPDF {
            let pdf = try STPDFReader.open(bytes)
            if edits.values.contains(where: { $0.items.contains { $0.kind.isMask } }) {
                return try rasterPDF(pdf, edits: edits)
            }
            for (page, sheet) in edits {
                let index = UInt(page)
                _ = try pdf.takeMarkup(index)
                for item in sheet.items {
                    try Task.checkCancellation()
                    try pdf.addMarkup(item.native, page: index, turns: UInt(sheet.turns))
                }
                if sheet.turns != 0 { try pdf.rotatePage(index, turns: UInt(sheet.turns)) }
            }
            return try pdf.editedData()
        }
        guard let sheet = edits[0], !sheet.items.isEmpty || sheet.turns != 0 else { throw PreviewError.unsupported }
        let reader = try Self.reader(bytes)
        if sheet.items.isEmpty {
            if isJPEG && jpeg { return try reader.rotatedJPEG(UInt(sheet.turns)) }
            if type == .png, !jpeg, let image = try? reader.rotatedPNG(UInt(sheet.turns)) {
                return try image.encoded(jpeg: false, maximumBytes: 128 << 20)
            }
        }
        let image = try sheet.composite(reader.original().image, opaque: jpeg)
        try Task.checkCancellation()
        return try STDecodedImage(image: image).encoded(jpeg: jpeg, maximumBytes: 128 << 20)
    }

    // A new document containing only rendered pixels also drops shared image streams, attachments, OCR and old revisions.
    private func rasterPDF(_ pdf: STPDFReader, edits: [Int: MarkupSheet]) throws -> Data {
        let data = NSMutableData()
        guard let consumer = CGDataConsumer(data: data), let context = CGContext(consumer: consumer, mediaBox: nil, nil)
        else { throw CocoaError(.fileWriteUnknown) }
        let limit = 128 << 20
        for page in 0..<pages {
            try Task.checkCancellation()
            try autoreleasepool {
                let sheet = edits[page] ?? MarkupSheet()
                if edits[page] != nil { _ = try pdf.takeMarkup(UInt(page)) }
                var size = CGSize.zero
                try pdf.pageSize(&size, page: UInt(page))
                guard size.width > 0, size.height > 0, max(size.width, size.height) <= 14400 else { throw PreviewError.unsupported }
                let bitmap = try sheet.composite(pdf.raster(forPage: UInt(page)).image, opaque: true)
                var box = CGRect(origin: .zero, size: sheet.size(size))
                context.beginPage(mediaBox: &box)
                context.draw(bitmap, in: box)
                context.endPage()
            }
            guard data.length <= limit else { throw CocoaError(.fileWriteOutOfSpace) }
        }
        context.closePDF()
        guard data.length > 0, data.length <= limit, try STPDFReader.open(data as Data).pageCount == pages else {
            throw CocoaError(.fileWriteUnknown)
        }
        return data as Data
    }
}

private extension MarkupAnnotation {
    nonisolated init(_ mark: STPDFMarkup, page: Int) throws {
        let points = mark.points.map(\.pointValue)
        guard let kind = Kind(rawValue: mark.kind), !kind.isMask,
              let start = points.first, let item = kind == .text
                ? Self(page: page, text: mark.text, at: start, color: mark.color.cgColor)
                : Self(page: page, points: points, color: mark.color.cgColor, kind: kind)
        else { throw PreviewError.unsupported }
        self = item
        if kind == .text {
            fontName = mark.fontName
            fontSize = mark.fontSize
            textTurns = mark.textTurns
        } else {
            width = mark.width
            fill = mark.fill?.cgColor
        }
        guard isValid else { throw PreviewError.unsupported }
    }

    nonisolated var native: STPDFMarkup {
        let mark = STPDFMarkup()
        mark.kind = kind.rawValue
        mark.points = points.map { NSValue(point: $0) }
        mark.color = NSColor(cgColor: color) ?? .red
        mark.fill = fill.flatMap(NSColor.init(cgColor:))
        mark.width = width
        mark.text = text
        mark.fontName = fontName
        mark.fontSize = fontSize
        mark.textTurns = textTurns
        return mark
    }
}
