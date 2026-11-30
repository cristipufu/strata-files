import Foundation
import StrataModel
import StrataSupport
import Synchronization

/// The decoder and any subsequent export share the identity of the file that supplied these bytes.
nonisolated struct PreviewFileSnapshot: Sendable {
    let source: FileReadSource
    let bytes: Data
    private static let chunkSize = 1 << 20

    static func read(_ url: URL, limit: Int, reader: @escaping FileRead.Reader = { try $0.read(upToCount: $1) }) async throws -> Self {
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

    private init(_ url: URL, limit: Int, reader: FileRead.Reader, checkCancellation: () throws -> Void) throws {
        source = try FileReadSource(url)
        guard source.size > 0, source.size <= limit else { throw PreviewError.unsupported }
        let file = try source.open()
        defer { try? file.close() }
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
