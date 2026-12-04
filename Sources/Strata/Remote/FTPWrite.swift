import CFTPRead
import Foundation

nonisolated struct FTPUploadInput: Sendable {
    let size: Int64
    let read: @Sendable (Int64, Int) throws -> Data
    let verify: @Sendable () throws -> Void

    init(_ local: UploadSource) {
        size = local.fingerprint.size
        read = { try local.read(offset: $0, length: $1) }
        verify = local.verify
    }

    init(_ pipe: RemoteRelayPipe) {
        size = pipe.size
        read = { _, length in try pipe.read(length) }
        verify = pipe.verifyEnd
    }
}

nonisolated enum FTPMutation: Sendable {
    case mkdir(String), delete(String), rmdir(String), rename(String, String), store(String, FTPUploadInput?)
    var paths: [String] {
        switch self {
        case .mkdir(let path), .delete(let path), .rmdir(let path), .store(let path, _): [path]
        case .rename(let source, let destination): [source, destination]
        }
    }
    var commands: (String?, String?) {
        func argument(_ path: String) -> String { "." + path }
        switch self {
        case .mkdir(let path): return ("MKD " + argument(path), nil)
        case .rmdir(let path): return ("RMD " + argument(path), nil)
        case .delete(let path): return ("DELE " + argument(path), nil)
        case .rename(let a, let b): return ("RNFR " + argument(a), "RNTO " + argument(b))
        case .store: return (nil, nil)
        }
    }
}

nonisolated struct FTPReplyError: LocalizedError {
    let code: Int
    let detail: String
    var errorDescription: String? { detail }
}

/// curl consumes this input synchronously on one worker. Only the cancellation flags are shared.
nonisolated final class FTPWriteRequest: @unchecked Sendable {
    let stop: StopFlag
    let closed: StopFlag
    private let source: FTPUploadInput?
    private let progress: @Sendable (Int64) -> Void
    private var offset: Int64 = 0
    private var failure: Error?
    var stopped: Bool { closed.isSet || stop.isSet }
    init(operation: FTPMutation, stop: StopFlag, closed: StopFlag, progress: @escaping @Sendable (Int64) -> Void) {
        if case .store(_, let file) = operation { source = file } else { source = nil }
        self.stop = stop
        self.closed = closed
        self.progress = progress
    }

    private func provide(_ buffer: UnsafeMutableRawPointer, capacity: Int) -> Int {
        guard !stopped else { return -1 }
        guard let source, offset < source.size else { return 0 }
        do {
            let length = Int(min(Int64(capacity), source.size - offset))
            let bytes = try source.read(offset, length)
            bytes.copyBytes(to: buffer.assumingMemoryBound(to: UInt8.self), count: length)
            offset += Int64(length)
            progress(offset)
            return length
        } catch { failure = error; return -1 }
    }

    static func send(_ operation: FTPMutation, _ url: URL, _ user: String, _ password: String, _ tls: Bool, _ request: FTPWriteRequest) throws {
        let (first, second) = operation.commands
        var reply = 0
        let result = STFTPWrite(url.absoluteString, user, password, tls, nil, first, second, request.source?.size ?? 0,
            Unmanaged.passUnretained(request).toOpaque(), { pointer, bytes, capacity in
                guard let pointer, let bytes else { return -1 }
                return Unmanaged<FTPWriteRequest>.fromOpaque(pointer).takeUnretainedValue().provide(bytes, capacity: capacity)
            }, { pointer in
                guard let pointer else { return true }
                return Unmanaged<FTPWriteRequest>.fromOpaque(pointer).takeUnretainedValue().stopped
            }, &reply)
        if let failure = request.failure { throw failure }
        guard !request.stopped else { throw CancellationError() }
        guard result == 0 else { throw FTPReplyError(code: reply, detail: String(cString: STFTPError(result))) }
        try request.source?.verify()
    }
}
