import CNativeReaders
import Foundation
import StrataModel
import StrataSupport
import UniformTypeIdentifiers

/// Supplies the same upright, independently owned pixels to the image view and Live Text.
nonisolated struct StillImageReader: Sendable {
    let overview: CGImage
    let pixelSize: CGSize
    private let encodedOriginal: Data?

    var hasMoreDetail: Bool { encodedOriginal != nil }

    @concurrent func original() async throws -> CGImage {
        guard let encodedOriginal else { return overview }
        try Task.checkCancellation()
        let reader = try Self.open(encodedOriginal)
        let bitmap = try reader.original().image
        guard bitmap.width == Int(pixelSize.width), bitmap.height == Int(pixelSize.height) else {
            throw PreviewError.unsupported
        }
        return bitmap
    }

    private static let types: [UTType] = [.png, .jpeg, .heic, .heif, .tiff, .bmp, .gif, .webP]
    private static let byteLimit = 80 << 20
    private static let pixelLimit: UInt = 120_000_000
    private static let maximumSide: UInt = 4096

    static func supports(_ type: UTType?) -> Bool {
        guard let type else { return false }
        return types.contains(where: type.conforms(to:))
    }

    @concurrent static func read(_ url: URL) async throws -> Self {
        guard let result = await OwnThread.runUnlessCancelled({ Result { try bytes(at: url) } }) else {
            throw CancellationError()
        }
        let data = try result.get()
        try Task.checkCancellation()
        // A GIF, PNG, HEIF or TIFF can contain multiple frames. Preserve native playback and paging.
        let reader = try open(data)
        guard supports(UTType(reader.metadata.typeIdentifier)),
              let decoded = try? reader.thumbnail(maximumSide: maximumSide) else { throw PreviewError.unsupported }
        let metadata = reader.metadata
        let swapsAxes = (5...8).contains(metadata.orientation)
        let size = CGSize(width: swapsAxes ? metadata.height : metadata.width,
                          height: swapsAxes ? metadata.width : metadata.height)
        let overview = decoded.image
        let needsOriginal = Int(size.width) != overview.width || Int(size.height) != overview.height
        return Self(overview: overview, pixelSize: size, encodedOriginal: needsOriginal ? data : nil)
    }

    private static func open(_ data: Data) throws -> STImageReader {
        guard let reader = try? STImageReader.open(data, byteLimit: UInt(byteLimit), pixelLimit: pixelLimit, frameLimit: 1)
        else { throw PreviewError.unsupported }
        return reader
    }

    private static func bytes(at url: URL) throws -> Data {
        try DatalessFile.withoutMaterializing {
            let source = try FileReadSource(url)
            guard source.size > 0, source.size <= byteLimit else { throw PreviewError.unsupported }
            let file = try source.open()
            defer { try? file.close() }
            let count = Int(source.size)
            guard let data = try FileRead.chunk(file, upToCount: count), data.count == count else {
                throw CocoaError(.fileReadCorruptFile)
            }
            try source.verify(file)
            return data
        }
    }
}
