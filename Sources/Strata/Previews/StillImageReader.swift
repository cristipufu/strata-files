import CNativeReaders
import Foundation
import StrataModel
import StrataSupport
import UniformTypeIdentifiers

/// Supplies the same upright, independently owned pixels to the image view and Live Text.
nonisolated enum StillImageReader {
    private static let types: [UTType] = [.png, .jpeg, .heic, .heif, .tiff, .bmp, .gif, .webP]
    private static let byteLimit = 80 << 20
    private static let pixelLimit: UInt = 120_000_000
    private static let maximumSide: UInt = 4096

    static func supports(_ type: UTType?) -> Bool {
        guard let type else { return false }
        return types.contains(where: type.conforms(to:))
    }

    @concurrent static func read(_ url: URL) async throws -> CGImage {
        guard let result = await OwnThread.runUnlessCancelled({ Result { try bytes(at: url) } }) else {
            throw CancellationError()
        }
        let data = try result.get()
        try Task.checkCancellation()
        // A GIF, PNG, HEIF or TIFF can contain multiple frames. Preserve native playback and paging.
        guard let reader = try? STImageReader.open(data, byteLimit: UInt(byteLimit), pixelLimit: pixelLimit, frameLimit: 1),
              supports(UTType(reader.metadata.typeIdentifier)),
              let decoded = try? reader.thumbnail(maximumSide: maximumSide) else { throw PreviewError.unsupported }
        return decoded.image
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
