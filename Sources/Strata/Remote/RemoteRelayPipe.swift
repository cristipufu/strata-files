import Darwin
import Foundation
import Synchronization

/// One producer and one consumer. The socket buffer supplies backpressure and shutdown wakes either side on cancellation.
nonisolated final class RemoteRelayPipe: Sendable {
    let reader: FileHandle
    private let writer: FileHandle
    private let outcome = Mutex<Result<Void, any Error>?>(nil)

    let size: Int64
    private let written = Mutex<Int64>(0)
    private let cancelled = StopFlag()

    init(size: Int64) throws {
        guard size >= 0 else { throw S3Error.changed }
        self.size = size
        var sockets: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0 else { throw POSIXError(.ENOBUFS) }
        reader = FileHandle(fileDescriptor: sockets[0], closeOnDealloc: true)
        writer = FileHandle(fileDescriptor: sockets[1], closeOnDealloc: true)
        var enabled: Int32 = 1
        guard setsockopt(sockets[1], SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout.size(ofValue: enabled))) == 0,
              fcntl(sockets[1], F_SETFL, O_NONBLOCK) == 0,
              fcntl(sockets[0], F_SETFD, FD_CLOEXEC) == 0, fcntl(sockets[1], F_SETFD, FD_CLOEXEC) == 0 else { throw POSIXError(.EIO) }
    }

    func write(_ bytes: Data) throws {
        try written.withLock { count in
            guard Int64(bytes.count) <= size - count else { throw S3Error.changed }
            count += Int64(bytes.count)
        }
        let descriptor = writer.fileDescriptor
        try bytes.withUnsafeBytes { block in
            guard let start = block.baseAddress else { return }
            var offset = 0
            while offset < block.count {
                guard !cancelled.isSet else { throw CancellationError() }
                let count = Darwin.send(descriptor, start.advanced(by: offset), min(16 << 10, block.count - offset), MSG_DONTWAIT)
                if count > 0 { offset += count; continue }
                if count < 0 && errno == EINTR { continue }
                guard count < 0, errno == EAGAIN || errno == EWOULDBLOCK else { throw POSIXError(.EPIPE) }
                var socket = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
                guard poll(&socket, 1, 200) >= 0 || errno == EINTR else { throw POSIXError(.EIO) }
            }
        }
    }

    func finish(_ result: Result<Void, any Error>) {
        let verified = result.flatMap { written.withLock { $0 == size } ? .success(()) : Result<Void, any Error>.failure(S3Error.changed) }
        outcome.withLock { $0 = verified }
        shutdown(writer.fileDescriptor, SHUT_WR)
    }

    func cancel() {
        cancelled.set()
        shutdown(reader.fileDescriptor, SHUT_RDWR)
        shutdown(writer.fileDescriptor, SHUT_RDWR)
    }

    /// The sender validates its source before reporting EOF. A short read or a failed source never authorizes publication.
    func verifyEnd() throws {
        guard (try FileRead.chunk(reader, upToCount: 1))?.isEmpty != false else { throw S3Error.changed }
        guard let result = outcome.withLock({ $0 }) else { throw CancellationError() }
        try result.get()
    }

    func read(_ length: Int) throws -> Data {
        var data = Data()
        data.reserveCapacity(length)
        while data.count < length {
            guard let next = try FileRead.chunk(reader, upToCount: length - data.count), !next.isEmpty else {
                try verifyEnd()
                throw S3Error.changed
            }
            data.append(next)
        }
        return data
    }

    func transfer(send: @escaping @Sendable () async throws -> Void, receive: @escaping @Sendable () async throws -> Void) async throws {
        try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { [self] in
                    do { try await send(); finish(.success(())) }
                    catch { finish(.failure(error)); throw error }
                }
                group.addTask { [self] in
                    do { try await receive() }
                    catch { cancel(); throw error }
                }
                do { while let _ = try await group.next() {} }
                catch { cancel(); group.cancelAll(); throw error }
            }
        } onCancel: { self.cancel() }
    }
}

/// A disk revision can be reopened after a restart. A relay reads sequentially and verifies the producer before
/// releasing the last part, including on services that publish automatically when they receive that part.
nonisolated struct UploadPayload: Sendable {
    let size: Int64
    let fingerprint: UploadFingerprint?
    let read: @Sendable (Int64, Int) async throws -> Data
    let verify: @Sendable () async throws -> Void

    init(_ local: UploadSource) {
        size = local.fingerprint.size
        fingerprint = local.fingerprint
        read = { try local.read(offset: $0, length: $1) }
        verify = { try local.verify() }
    }

    init(pipe: RemoteRelayPipe, size: Int64) {
        self.size = size
        fingerprint = nil
        read = { offset, length in
            try await OwnThread.run {
                Result {
                    let bytes = try pipe.read(length)
                    if offset + Int64(length) == size { try pipe.verifyEnd() }
                    return bytes
                }
            }.get()
        }
        verify = { try await OwnThread.run { Result { try pipe.verifyEnd() } }.get() }
    }
}
