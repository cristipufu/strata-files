import Darwin
import Foundation

/// A restart may reopen this exact revision. An open descriptor keeps each part on the same inode.
package nonisolated struct UploadFingerprint: Codable, Equatable, Sendable {
    let device: Int32
    let inode: UInt64
    let size: Int64
    let birth: Int
    let birthNS: Int
    let changed: Int
    let changedNS: Int

    package init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
        size = info.st_size
        birth = info.st_birthtimespec.tv_sec
        birthNS = info.st_birthtimespec.tv_nsec
        changed = info.st_ctimespec.tv_sec
        changedNS = info.st_ctimespec.tv_nsec
    }
}

nonisolated final class UploadSource: Sendable {
    let fingerprint: UploadFingerprint
    private let source: FileReadSource
    private let handle: FileHandle

    init(_ url: URL) throws {
        let source = try FileReadSource(url, resolveParent: false)
        let handle = try source.open()
        var info = stat()
        guard fstat(handle.fileDescriptor, &info) == 0, info.st_size >= 0 else { throw POSIXError(.ESTALE) }
        self.source = source
        self.handle = handle
        fingerprint = UploadFingerprint(info)
    }

    func verify() throws {
        do { try source.verify(handle) }
        catch { throw S3Error.changed }
    }

    func read(offset: Int64, length: Int) throws -> Data {
        guard offset >= 0, length > 0, offset <= fingerprint.size, length <= fingerprint.size - offset else { throw S3Error.badResponse }
        var data = Data(count: length)
        try data.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            guard let start = bytes.baseAddress else { throw CocoaError(.fileReadUnknown) }
            var read = 0
            while read < length {
                try Task.checkCancellation()
                let n = pread(handle.fileDescriptor, start.advanced(by: read), length - read, offset + Int64(read))
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw CocoaError(.fileReadUnknown) }
                read += n
            }
        }
        try verify()
        return data
    }
}
