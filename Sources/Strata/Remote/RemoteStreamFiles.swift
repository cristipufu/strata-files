import Foundation
import UniformTypeIdentifiers

extension RemoteFiles {
    /// Whether `url` is a video or song not yet fetched from a server that can stream it: then it plays from
    /// `streamURL(for:)` instead of being fetched whole first.
    package nonisolated func canStream(_ url: URL) -> Bool {
        guard let (server, _) = copies.server(containing: url), server.kind == .webdav, copies.isPlaceholder(url) else { return false }
        return Self.isStreamable(url)
    }

    package nonisolated static func isStreamable(_ url: URL) -> Bool {
        guard let type = UTType(filenameExtension: url.pathExtension) else { return false }
        return type.conforms(to: .audiovisualContent)
    }

    /// A local address a player streams `url`'s file from (see `MediaStreamServer`).
    package func streamURL(for url: URL) async throws -> URL {
        guard let (server, top) = copies.server(containing: url), !closing.contains(server.id),
              let path = RemoteCopies.remotePath(of: url, top: top) else { throw RemoteError.unknownServer }
        let backend = try await backend(for: server)
        guard let source = backend as? any RemoteStreamSource else { throw POSIXError(.ENOTSUP) }
        return try await streams.url(for: source, path: path, name: url.lastPathComponent)
    }
}
