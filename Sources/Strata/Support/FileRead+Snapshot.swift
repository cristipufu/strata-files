import Foundation

nonisolated extension FileRead {
    private static let chunkSize = 1 << 20

    /// A snapshot takes exactly the size approved by the caller, even if the file grows during a short read.
    package static func localContents(_ file: FileHandle, size: Int,
                                      read: Reader = { try $0.read(upToCount: $1) },
                                      checkCancellation: () throws -> Void) throws -> Data {
        guard DatalessFile.materializesNothing else { throw POSIXError(.EDEADLK) }
        var status = stat()
        guard fstat(file.fileDescriptor, &status) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard size >= 0, status.st_mode & S_IFMT == S_IFREG, status.st_size == size else { throw POSIXError(.ESTALE) }
        guard !DatalessFile.isDataless(status) else { throw POSIXError(.EDEADLK) }
        var data = Data()
        data.reserveCapacity(size)
        while data.count < size {
            try checkCancellation()
            let count = min(chunkSize, size - data.count)
            guard let part = try chunk(file, upToCount: count, read: read),
                  !part.isEmpty, part.count <= count else { throw CocoaError(.fileReadCorruptFile) }
            data.append(part)
        }
        return data
    }
}
