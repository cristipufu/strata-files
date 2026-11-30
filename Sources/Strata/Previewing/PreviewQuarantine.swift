import Foundation

nonisolated enum PreviewQuarantine {
    static func read(_ fd: Int32) throws -> Data? {
        let count = fgetxattr(fd, "com.apple.quarantine", nil, 0, 0, 0)
        if count < 0, errno == ENOATTR || errno == ENOTSUP { return nil }
        guard count >= 0, count <= 4096 else { throw POSIXError(.EIO) }
        guard count > 0 else { return nil }
        var data = Data(count: count)
        let read = data.withUnsafeMutableBytes { fgetxattr(fd, "com.apple.quarantine", $0.baseAddress, count, 0, 0) }
        guard read == count else { throw POSIXError(.EIO) }
        return data
    }

    static func apply(_ fd: Int32, quarantine: Data?) throws {
        guard let quarantine else { return }
        let result = quarantine.withUnsafeBytes { fsetxattr(fd, "com.apple.quarantine", $0.baseAddress, quarantine.count, 0, 0) }
        guard result == 0 || errno == ENOTSUP else { throw POSIXError(.EIO) }
    }
}
