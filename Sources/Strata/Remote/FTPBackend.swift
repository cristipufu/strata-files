import CFTPRead
import Foundation

/// A login's FTP namespace. An index or transfer can only reach safe components beneath that login's home.
nonisolated final class FTPBackend: RemoteBackend {
    typealias Read = @Sendable (URL, String, String, Bool, Bool, FTPReceiver) throws -> Void
    private let server: RemoteServer
    private let password: String
    private let read: Read
    private let closed = StopFlag()

    init(server: RemoteServer, password: String?, read: @escaping Read = FTPBackend.perform) throws {
        guard server.kind == .ftp, server.validate() == nil else { throw RemoteError.unknownServer }
        let password = password ?? (server.needsPassword ? "" : "anonymous@")
        guard !password.isEmpty, !password.utf8.contains(where: { $0 == 0 || $0 == 10 || $0 == 13 }) else { throw RemoteError.refused(String(localized: "Enter the server password.")) }
        self.server = server
        self.password = password
        self.read = read
    }

    var isAlive: Bool { !closed.isSet }
    func close() { closed.set() }
    func home() async throws -> String { "/" }

    private func url(_ path: String, listing: Bool) throws -> URL {
        let parts = path == "/" ? [] : Array(path.dropFirst().split(separator: "/", omittingEmptySubsequences: false))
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
        let sink = FTPReceiver(limit: 32 << 20, file: nil, closed: closed, stop: StopFlag(), progress: { _ in })
        try await receive(path, listing: true, sink: sink)
        return try FTPListing.entries(sink.data) { Task.isCancelled || sink.stopped }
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
            var opened = stat(), named = stat()
            if fstat(fd, &opened) == 0, fstatat(parent, name, &named, AT_SYMLINK_NOFOLLOW) == 0,
               FileIdentity.from(opened) == FileIdentity.from(named) { unlinkat(parent, name, 0) }
            throw error
        }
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
        let entries = try await list(RemotePath.parent(path))
        guard let item = entries.first(where: { $0.name == RemotePath.name(path) }) else { return nil }
        switch item.kind { case .file: return .file; case .directory: return .folder; case .symlink: return .link; case .other: return .other }
    }

    static var readOnly: RemoteError { .refused(String(localized: "FTP connections support browsing and downloading.")) }
    func upload(_ source: URL, to path: String, modified: Date?, progress: @escaping @Sendable (Int64) -> Void, stop: StopFlag) async throws { throw Self.readOnly }
    func makeFolder(_ path: String) async throws { throw Self.readOnly }
    func rename(_ path: String, to newPath: String) async throws { throw Self.readOnly }
    func remove(_ path: String) async throws { throw Self.readOnly }
}

/// The curl worker alone calls accept and reads the result. Cancellation flags can be set from any thread.
nonisolated final class FTPReceiver: @unchecked Sendable {
    private let limit: Int64
    private let file: FileHandle?
    private let closed: StopFlag
    let stop: StopFlag
    private let progress: @Sendable (Int64) -> Void
    private var received: Int64 = 0
    private(set) var data = Data()
    private(set) var failure: Error?
    var stopped: Bool { stop.isSet || closed.isSet }

    init(limit: Int64, file: FileHandle?, closed: StopFlag, stop: StopFlag, progress: @escaping @Sendable (Int64) -> Void) {
        self.limit = limit; self.file = file; self.closed = closed; self.stop = stop; self.progress = progress
    }

    func accept(_ bytes: UnsafeRawPointer, count: Int) -> Bool {
        guard !stopped else { failure = CancellationError(); return false }
        let (next, overflow) = received.addingReportingOverflow(Int64(count))
        guard !overflow, next <= limit else { failure = CocoaError(.fileReadTooLarge); return false }
        do {
            let chunk = Data(bytes: bytes, count: count)
            if let file { try file.write(contentsOf: chunk) } else { data.append(chunk) }
            received = next
            progress(next)
            return true
        } catch { failure = error; return false }
    }
}
