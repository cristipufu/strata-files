import Foundation

/// Drains stdout and stderr fairly on the runner's worker thread. Neither stream can block the other.
/// The runner owns both descriptors and closes them after the last read.
nonisolated struct DiagnosticStreams {
    private static let exitPollMilliseconds: Int32 = 25
    private static let maximumFinalReads = 4

    struct Stream {
        var descriptor: Int32
        var bytes = Data()
        var truncated = false

        var interest: pollfd { pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0) }

        mutating func receive(_ events: Int16, buffer: inout [UInt8], limit: Int) throws {
            guard events != 0 else { return }
            let count = buffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
            if count < 0 && errno == EINTR { return }
            guard count >= 0 else { throw POSIXError(.EIO) }
            if count == 0 { descriptor = -1; return }
            let keep = min(count, limit - bytes.count)
            if keep > 0 { bytes.append(contentsOf: buffer.prefix(keep)) }
            if keep < count { truncated = true }
        }
    }

    private(set) var output: Stream
    private(set) var errors: Stream
    private let limit: Int
    private var buffer = [UInt8](repeating: 0, count: 64 << 10)

    init(output: Int32, errors: Int32, limit: Int) {
        self.output = Stream(descriptor: output)
        self.errors = Stream(descriptor: errors)
        self.limit = max(0, limit)
    }

    /// Check for child exit regularly, including when both streams have closed or neither is producing output.
    @discardableResult
    mutating func readAvailable(wait: Int32 = Self.exitPollMilliseconds) throws -> Bool {
        var watched = [output.interest, errors.interest]
        let ready = poll(&watched, 2, wait)
        if ready < 0 && errno == EINTR { return true }
        guard ready >= 0 else { throw POSIXError(.EIO) }
        guard ready > 0 else { return false }
        try output.receive(watched[0].revents, buffer: &buffer, limit: limit)
        try errors.receive(watched[1].revents, buffer: &buffer, limit: limit)
        return true
    }

    /// Collect bytes buffered at exit. Bound this final drain even if an inherited writer never stops.
    mutating func finish() throws {
        for _ in 0..<Self.maximumFinalReads {
            if try !readAvailable(wait: 0) { return }
        }
        if output.descriptor >= 0 { output.truncated = true }
        if errors.descriptor >= 0 { errors.truncated = true }
    }
}
