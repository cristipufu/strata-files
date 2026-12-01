import Foundation
import StrataSupport
import Synchronization

/// A regular file's bytes, read whole on a thread of its own without fetching it from the cloud. A decoder and any
/// later export share the identity of the file that supplied them.
nonisolated package struct FileSnapshot: Sendable {
    package let source: FileReadSource
    package let bytes: Data
    private static let chunkSize = 1 << 20

    /// Nil for an empty file or one larger than `limit`: nothing of it is read then. A file that changes while it's
    /// read throws, as does a read whose task is cancelled, which stops before its next chunk.
    package static func read(_ url: URL, limit: Int,
                             reader: @escaping FileRead.Reader = { try $0.read(upToCount: $1) }) async throws -> Self? {
        let cancelled = Mutex(false)
        let result = await withTaskCancellationHandler {
            await OwnThread.runUnlessCancelled {
                Result {
                    try DatalessFile.withoutMaterializing {
                        try Self(url, limit: limit, reader: reader) {
                            if cancelled.withLock({ $0 }) { throw CancellationError() }
                        }
                    }
                }
            }
        } onCancel: { cancelled.withLock { $0 = true } }
        guard let result else { throw CancellationError() }
        return try result.get()
    }

    private init?(_ url: URL, limit: Int, reader: FileRead.Reader, checkCancellation: () throws -> Void) throws {
        source = try FileReadSource(url)
        guard source.size > 0, source.size <= limit else { return nil }
        let file = try source.open()
        defer { try? file.close() }
        var status = stat()
        guard fstat(file.fileDescriptor, &status) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard !DatalessFile.isDataless(status) else { throw POSIXError(.EDEADLK) }
        let size = Int(source.size)
        var data = Data()
        data.reserveCapacity(size)
        while data.count < size {
            try checkCancellation()
            let count = min(Self.chunkSize, size - data.count)
            guard let part = try FileRead.chunk(file, upToCount: count, read: reader),
                  !part.isEmpty, part.count <= count else { throw CocoaError(.fileReadCorruptFile) }
            data.append(part)
        }
        try source.verify(file)
        bytes = data
    }
}
