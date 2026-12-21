import Foundation
import StrataSupport
import Synchronization

/// A regular file's bytes, read whole on a thread of its own without fetching it from the cloud. A decoder and any
/// later export share the identity of the file that supplied them.
nonisolated package struct FileSnapshot: Sendable {
    package let source: FileReadSource
    package let bytes: Data

    /// Nil for an empty file or one larger than `limit`: nothing of it is read then. A file that changes while it's
    /// read throws, as does a read whose task is cancelled, which stops before its next chunk.
    package static func read(_ url: URL, limit: Int,
                             reader: @escaping FileRead.Reader = { try $0.read(upToCount: $1) },
                             matching: @escaping @Sendable (FileIdentity) -> Bool = { _ in true }) async throws -> Self? {
        let cancelled = Mutex(false)
        let result = await withTaskCancellationHandler {
            await OwnThread.runUnlessCancelled {
                Result {
                    try DatalessFile.withoutMaterializing {
                        guard DatalessFile.materializesNothing else { throw POSIXError(.EDEADLK) }
                        let source = try FileReadSource(url)
                        guard matching(source.chosen.identity) else { throw FileIdentity.Mismatch() }
                        return try Self(source, limit: limit, reader: reader) {
                            if cancelled.withLock({ $0 }) { throw CancellationError() }
                        }
                    }
                }
            }
        } onCancel: { cancelled.withLock { $0 = true } }
        guard let result else { throw CancellationError() }
        return try result.get()
    }

    private init?(_ source: FileReadSource, limit: Int, reader: FileRead.Reader, checkCancellation: () throws -> Void) throws {
        self.source = source
        guard source.size > 0, source.size <= limit else { return nil }
        let file = try source.open()
        defer { try? file.close() }
        bytes = try FileRead.localContents(file, size: Int(source.size), read: reader, checkCancellation: checkCancellation)
        try source.verify(file)
    }
}
