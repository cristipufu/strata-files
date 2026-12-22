import CNativeReaders
import Foundation
import UniformTypeIdentifiers

/// What ImageIO says of an image file: dimensions, orientation, camera, location and the rest.
nonisolated package enum ImageFileMetadata {
    /// ImageIO copies whatever it is handed whole, and a camera's CR3 or DNG, or a TIFF whose directory comes last,
    /// keeps its details where only the whole file reaches: a larger file (a disk image named `.raw`, say) has no
    /// details rather than costing its size in memory. A 100-megapixel camera's uncompressed RAW file still fits.
    package static let byteLimit = 256 << 20

    @concurrent package static func read(_ url: URL, contentType: UTType?,
                                         byteLimit: Int = ImageFileMetadata.byteLimit) async -> STImageMetadata? {
        try? await readLocal(url, contentType: contentType, byteLimit: byteLimit, matching: { _ in true })
    }

    /// An unavailable source is retryable. An image without dimensions is a completed read.
    @concurrent static func readLocal(_ url: URL, contentType: UTType?, byteLimit: Int = ImageFileMetadata.byteLimit,
                                      matching: @escaping @Sendable (FileIdentity) -> Bool) async throws -> STImageMetadata? {
        guard let snapshot = try await FileSnapshot.read(url, limit: byteLimit, matching: matching) else { return nil }
        try Task.checkCancellation()
        return try? STImageReader.metadata(from: snapshot.bytes, typeHint: contentType?.identifier)
    }
}
