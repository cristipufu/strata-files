import AVFoundation
import Foundation
import CNativeReaders
import StrataMediaSource
import StrataSupport
import UniformTypeIdentifiers

/// Dimensions in display orientation, and a movie or audio file's playing time.
nonisolated package struct MediaInfo: Equatable, Sendable {
    package var width: Int?
    package var height: Int?
    package var duration: Double?

    package init(width: Int? = nil, height: Int? = nil, duration: Double? = nil) {
        self.width = width
        self.height = height
        self.duration = duration
    }

    package init(imageMetadata: STImageMetadata) {
        let rotated = (5...8).contains(imageMetadata.orientation)
        self.init(width: rotated ? imageMetadata.height : imageMetadata.width,
                  height: rotated ? imageMetadata.width : imageMetadata.height)
    }

    package var dimensions: String? {
        guard let width, let height, width > 0, height > 0 else { return nil }
        return "\(width) × \(height)"
    }

    package var pixels: Double { Double(width ?? 0) * Double(height ?? 0) }

    package var durationText: String? {
        guard let duration, duration.isFinite, duration >= 0, duration < Double(Int.max / 2) else { return nil }
        let seconds = Int(duration.rounded())
        if seconds >= 3600 { return "\(seconds / 3600):" + String(format: "%02d:%02d", seconds / 60 % 60, seconds % 60) }
        return "\(seconds / 60):" + String(format: "%02d", seconds % 60)
    }

    /// Nil means the file wasn't available to read. A completed read with no usable details is cacheable.
    @concurrent
    package static func read(_ url: URL, contentType: UTType?,
                             isDataless: @Sendable (URL) -> Bool = { DatalessFile.isDataless($0.path) },
                             matching: @escaping @Sendable (FileIdentity) -> Bool = { _ in true }) async -> Self? {
        guard !Task.isCancelled, url.isFileURL, !isDataless(url) else { return nil }
        let result: Self?
        if contentType?.conforms(to: .image) == true {
            do {
                if let metadata = try await ImageFileMetadata.readLocal(url, contentType: contentType, matching: matching),
                   metadata.width > 0, metadata.height > 0 {
                    result = Self(imageMetadata: metadata)
                } else { result = Self() }
            } catch { return nil }
        } else if let contentType, contentType.conforms(to: .audiovisualContent) {
            result = await withAsset(url, contentType: contentType, matching: matching) { await readAsset($0) }
        } else { return Self() }
        return Task.isCancelled || isDataless(url) ? nil : result
    }

    /// A malformed movie can ask for its entire contents. A metadata lookup only gets a bounded sample.
    private static let metadataByteLimit: Int64 = 64 << 20

    static func withAsset<Value: Sendable>(
        _ url: URL, contentType: UTType, matching: @Sendable (FileIdentity) -> Bool = { _ in true },
        _ work: @escaping @Sendable (AVURLAsset) async -> Value
    ) async -> Value? {
        guard !Task.isCancelled, let source = try? await FileReadSource.local(url),
              matching(source.chosen.identity), !Task.isCancelled else { return nil }
        return try? await source.read(allowingMaterialization: false) { file in
            try await PinnedMediaResource.read(descriptor: file.fileDescriptor, length: source.size,
                                               type: contentType.identifier, byteLimit: metadataByteLimit, work)
        }
    }

    @concurrent package static func readAsset(_ asset: AVURLAsset) async -> Self {
        guard !Task.isCancelled else { return Self() }
        let duration = try? await asset.load(.duration).seconds
        guard !Task.isCancelled else { return Self() }
        var result = Self(duration: duration.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil })
        if let track = try? await asset.loadTracks(withMediaType: .video).first,
           !Task.isCancelled,
           let (size, transform) = try? await track.load(.naturalSize, .preferredTransform) {
            let displayed = size.applying(transform)
            let width = abs(displayed.width), height = abs(displayed.height)
            if width.isFinite, height.isFinite, width > 0, height > 0, width < 1_000_000, height < 1_000_000 {
                result.width = Int(width.rounded())
                result.height = Int(height.rounded())
            }
        }
        return result
    }
}
