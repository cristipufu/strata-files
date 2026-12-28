import CoreGraphics
import Foundation

extension MarkupSheet {
    nonisolated func composite(_ source: CGImage, opaque: Bool) throws -> CGImage {
        let size = size(CGSize(width: source.width, height: source.height))
        let rect = CGRect(origin: .zero, size: size)
        let alpha: CGImageAlphaInfo = opaque ? .noneSkipLast : .premultipliedLast
        guard let context = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: alpha.rawValue) else { throw CocoaError(.fileWriteUnknown) }
        if opaque {
            context.setFillColor(CGColor.white)
            context.fill(rect)
        }
        drawImage(source, in: context, rect: rect)
        for item in items where !item.kind.isMask {
            try Task.checkCancellation()
            item.draw(in: context, rect: rect)
        }
        // Never sample a secret into a neighbouring block, even if a mosaic crosses a blackout.
        let blackouts = items.filter { $0.kind == .redact }.map { $0.bounds(in: rect).integral.intersection(rect) }
        context.setShouldAntialias(false)
        context.setFillColor(CGColor.black)
        context.fill(blackouts)
        if items.contains(where: { $0.kind == .pixelate }) {
            guard let image = context.makeImage() else { throw CocoaError(.fileWriteUnknown) }
            for item in items where item.kind == .pixelate {
                try Task.checkCancellation()
                let area = item.bounds(in: rect).integral.intersection(rect)
                guard let mosaic = Self.mosaic(image, area: area) else { throw CocoaError(.fileWriteUnknown) }
                context.interpolationQuality = .none
                context.draw(mosaic, in: area)
            }
            context.fill(blackouts)
        }
        guard let result = context.makeImage() else { throw CocoaError(.fileWriteUnknown) }
        return result
    }

    package nonisolated static func mosaic(_ image: CGImage, area: CGRect) -> CGImage? {
        let crop = CGRect(x: area.minX, y: CGFloat(image.height) - area.maxY, width: area.width, height: area.height)
        let step = max(4, min(CGFloat(image.width), CGFloat(image.height)) / 55)
        guard !area.isEmpty, let part = image.cropping(to: crop),
              let small = CGContext(data: nil, width: max(1, Int(area.width / step)), height: max(1, Int(area.height / step)),
                                    bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        small.interpolationQuality = .high
        small.draw(part, in: CGRect(x: 0, y: 0, width: small.width, height: small.height))
        return small.makeImage()
    }
}
