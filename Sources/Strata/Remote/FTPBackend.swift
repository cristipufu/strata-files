import CFTPRead
import Foundation

/// A login's FTP namespace. An index or transfer can only reach safe components beneath that login's home.
nonisolated final class FTPBackend: RemoteBackend, RemoteRelaySource, RemoteRelayDestination {
    typealias Read = @Sendable (URL, String, String, Bool, Bool, FTPReceiver) throws -> Void
    typealias Write = @Sendable (FTPMutation, URL, String, String, Bool, FTPWriteRequest) throws -> Void
    private let write: Write
    private let server: RemoteServer
    private let password: String
    private let read: Read
    private let closed = StopFlag()

    convenience init(server: RemoteServer, password: String?, read: @escaping Read = FTPBackend.perform) throws {
        try self.init(server: server, password: password, write: FTPWriteRequest.send, read: read)
    }

    init(server: RemoteServer, password: String?, write: @escaping Write, read: @escaping Read) throws {
        guard server.kind == .ftp, server.validate() == nil else { throw RemoteError.unknownServer }
        let password = password ?? (server.needsPassword ? "" : "anonymous@")
        guard !password.isEmpty, !password.utf8.contains(where: { $0 == 0 || $0 == 10 || $0 == 13 }) else { throw RemoteError.refused(String(localized: "Enter the server password.")) }
        self.server = server
        self.password = password
        self.write = write
        self.read = read
    }

    var isAlive: Bool { !closed.isSet }
    func close() { closed.set() }
    func home() async throws -> String { "/" }

    private func url(_ path: String, listing: Bool) throws -> URL {
        let relative = path.dropFirst()
        let item = listing && relative.last == "/" ? relative.dropLast() : relative
        let parts = item.isEmpty ? [] : item.split(separator: "/", omittingEmptySubsequences: false)
        guard path.hasPrefix("/"), RemoteServer.isValidPath(path), parts.allSatisfy({ ContainerCopies.isSafeName(String($0)) }),
              listing || !parts.isEmpty, let protection = server.ftpProtection else { throw POSIXError(.EINVAL) }
        var components = URLComponents()
        components.scheme = protection == .implicit ? "ftps" : "ftp"
        components.host = server.host.contains(":") ? "[\(server.host)]" : server.host
        components.port = server.port ?? protection.defaultPort
        let encodedParts = try parts.map { part in
            guard let encoded = String(part).addingPercentEncoding(withAllowedCharacters: .init(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")) else { throw POSIXError(.EINVAL) }
            return encoded
        }
        components.percentEncodedPath = "/" + encodedParts.joined(separator: "/") + (listing && !parts.isEmpty ? "/" : "")
        guard let url = components.url else { throw POSIXError(.EINVAL) }
        return url
    }

    @concurrent func list(_ path: String) async throws -> [ListedEntry] {
        try await entries(path, forMutation: false)
    }

    func entries(_ path: String, forMutation: Bool) async throws -> [ListedEntry] {
        let sink = FTPReceiver(limit: 32 << 20, file: nil, closed: closed, stop: StopFlag(), progress: { _ in })
        try await receive(path, listing: true, sink: sink)
        return try FTPListing.entries(sink.data, includeUnsupported: forMutation) { Task.isCancelled || sink.stopped }
    }

    @concurrent func download(_ path: String, to destination: URL, limit: Int64, progress: @escaping @Sendable (Int64) -> Void, stop: StopFlag) async throws {
        let parent = try ChosenFile.openDirectory(destination.deletingLastPathComponent().path)
        defer { Darwin.close(parent) }
        let name = destination.lastPathComponent
        guard ContainerCopies.isSafeName(name) else { throw POSIXError(.EINVAL) }
        let fd = openat(parent, name, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        let sink = FTPReceiver(limit: limit, file: file, closed: closed, stop: stop, progress: progress)
        do { try await receive(path, listing: false, sink: sink) }
        catch {
            ChosenFile.removeCreatedEntry(fd, named: name, in: parent)
            throw error
        }
    }

    func send(_ path: String, through pipe: RemoteRelayPipe, stop: StopFlag) async throws {
        guard let original = try await checkedItem(path), original.kind == .file, original.size == pipe.size else { throw POSIXError(.ESTALE) }
        let sink = FTPReceiver(limit: pipe.size, file: nil, closed: closed, stop: stop, progress: { _ in }, consume: pipe.write)
        try await receive(path, listing: false, sink: sink)
        guard try await checkedItem(path) == original else { throw POSIXError(.ESTALE) }
    }

    private func receive(_ path: String, listing: Bool, sink: FTPReceiver) async throws {
        let url = try url(path, listing: listing)
        try Task.checkCancellation()
        let outcome = await withTaskCancellationHandler {
            await OwnThread.run { [self] in
                Result {
                    guard !sink.stopped else { throw CancellationError() }
                    try read(url, server.user ?? "anonymous", password, server.ftpProtection != .plain, listing, sink)
                    if let failure = sink.failure { throw failure }
                    guard !sink.stopped else { throw CancellationError() }
                }
            }
        } onCancel: { sink.stop.set() }
        try outcome.get()
    }

    private static func perform(url: URL, user: String, password: String, tls: Bool, listing: Bool, sink: FTPReceiver) throws {
        let result = STFTPRead(url.absoluteString, user, password, tls, listing, nil, Unmanaged.passUnretained(sink).toOpaque(), { context, bytes, size in
            guard let context, let bytes else { return false }
            return Unmanaged<FTPReceiver>.fromOpaque(context).takeUnretainedValue().accept(bytes, count: size)
        }, { context in
            guard let context else { return true }
            return Unmanaged<FTPReceiver>.fromOpaque(context).takeUnretainedValue().stopped
        })
        if let failure = sink.failure { throw failure }
        guard !sink.stopped else { throw CancellationError() }
        guard result == 0 else { throw RemoteError.refused(String(cString: STFTPError(result))) }
    }

    func kind(of path: String) async throws -> RemoteItemKind? {
        if path == "/" { return .folder }
        let entries = try await entries(RemotePath.parent(path), forMutation: true)
        guard let item = entries.first(where: { $0.name == RemotePath.name(path) }) else { return nil }
        switch item.kind { case .file: return .file; case .directory: return .folder; case .symlink: return .link; case .other: return .other }
    }

    func performMutation(_ operation: FTPMutation, stop: StopFlag = StopFlag(), progress: @escaping @Sendable (Int64) -> Void = { _ in }) async throws {
        for path in operation.paths { _ = try url(path, listing: false) }
        let endpoint: URL
        if case .store(let path, _) = operation { endpoint = try url(path, listing: false) }
        else { endpoint = try url("/", listing: true) }
        let request = FTPWriteRequest(operation: operation, stop: stop, closed: closed, progress: progress)
        try Task.checkCancellation()
        try await withTaskCancellationHandler {
            try await OwnThread.run { [self] in
                Result {
                    guard !request.stopped else { throw CancellationError() }
                    try write(operation, endpoint, server.user ?? "anonymous", password, server.ftpProtection != .plain, request)
                }
            }.get()
        } onCancel: { stop.set() }
    }

}

/// The curl worker alone calls accept and reads the result. Cancellation flags can be set from any thread.
nonisolated final class FTPReceiver: @unchecked Sendable {
    private let limit: Int64
    private let file: FileHandle?
    private let consume: (@Sendable (Data) throws -> Void)?
    private let closed: StopFlag
    let stop: StopFlag
    private let progress: @Sendable (Int64) -> Void
    private var received: Int64 = 0
    private(set) var data = Data()
    private(set) var failure: Error?
    var stopped: Bool { stop.isSet || closed.isSet }

    init(limit: Int64, file: FileHandle?, closed: StopFlag, stop: StopFlag, progress: @escaping @Sendable (Int64) -> Void, consume: (@Sendable (Data) throws -> Void)? = nil) {
        self.consume = consume
        self.limit = limit; self.file = file; self.closed = closed; self.stop = stop; self.progress = progress
    }

    func accept(_ bytes: UnsafeRawPointer, count: Int) -> Bool {
        guard !stopped else { failure = CancellationError(); return false }
        let (next, overflow) = received.addingReportingOverflow(Int64(count))
        guard !overflow, next <= limit else { failure = CocoaError(.fileReadTooLarge); return false }
        do {
            let chunk = Data(bytes: bytes, count: count)
            if let consume { try consume(chunk) } else if let file { try file.write(contentsOf: chunk) } else { data.append(chunk) }
            received = next
            progress(next)
            return true
        } catch { failure = error; return false }
    }
}
