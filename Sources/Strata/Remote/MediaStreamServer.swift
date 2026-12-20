import Foundation
import Network
import Synchronization
import UniformTypeIdentifiers

/// Plays a video or song on a server while it streams. A player (Strata's own preview, QuickTime Player, IINA, VLC…)
/// is given `http://127.0.0.1:<port>/<token>/<name>`; each range it asks for becomes one range read on the server.
///
/// Only this Mac can connect (the listener is bound to the loopback address), and only to files handed out here: a
/// token is a random UUID, forgotten after `lifetime` or when its server disconnects. Nothing is written to disk.
package nonisolated final class MediaStreamServer: Sendable {
    /// How long a handed-out address keeps working.
    static let lifetime: TimeInterval = 12 * 3600
    static let maxHeader = 16 << 10

    private struct Entry: Sendable {
        let source: any RemoteStreamSource
        let path: String
        let info: RemoteStreamInfo
        let mime: String
        let added: Date
    }

    private struct State {
        var listener: NWListener?
        var port: UInt16?
        var starting: [CheckedContinuation<UInt16, Error>] = []
        var entries: [String: Entry] = [:]
    }

    private let state = Mutex(State())
    private let queue = DispatchQueue(label: "Strata media streams")

    package init() {}

    /// The address a player streams `path` from.
    package func url(for source: any RemoteStreamSource, path: String, name: String) async throws -> URL {
        let info = try await source.streamInfo(path)
        let port = try await start()
        let token = UUID().uuidString
        let type = UTType(filenameExtension: (name as NSString).pathExtension)
        let entry = Entry(source: source, path: path, info: info, mime: type?.preferredMIMEType ?? "application/octet-stream", added: Date())
        state.withLock { state in
            let now = Date()
            state.entries = state.entries.filter { now.timeIntervalSince($0.value.added) < Self.lifetime && $0.value.source.isAlive }
            state.entries[token] = entry
        }
        let encoded = name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/?#;"))) ?? "media"
        guard let url = URL(string: "http://127.0.0.1:\(port)/\(token)/\(encoded)") else { throw POSIXError(.EINVAL) }
        return url
    }

    /// Forgets every address that streams from `source` (its server disconnected).
    package func forget(_ source: any RemoteBackend) {
        state.withLock { state in state.entries = state.entries.filter { $0.value.source !== source } }
    }

    private func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { (waiting: CheckedContinuation<UInt16, Error>) in
            let action = state.withLock { state -> (UInt16?, Bool) in
                if let port = state.port { return (port, false) }
                state.starting.append(waiting)
                return (nil, state.listener == nil)
            }
            if let port = action.0 { return waiting.resume(returning: port) }
            guard action.1 else { return }
            do { try listen() } catch { fail(error) }
        }
    }

    private func listen() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        parameters.allowLocalEndpointReuse = true
        let listener = try NWListener(using: parameters)
        state.withLock { $0.listener = listener }
        listener.stateUpdateHandler = { [weak self, weak listener] update in
            guard let self else { return }
            switch update {
            case .ready:
                guard let port = listener?.port?.rawValue else { return fail(POSIXError(.EADDRNOTAVAIL)) }
                let waiting = state.withLock { state -> [CheckedContinuation<UInt16, Error>] in
                    state.port = port
                    defer { state.starting = [] }
                    return state.starting
                }
                waiting.forEach { $0.resume(returning: port) }
            case .failed(let error):
                fail(error)
            case .cancelled:
                fail(CancellationError())
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return connection.cancel() }
            // Only this Mac: the listener is bound to 127.0.0.1, and anything else is turned away.
            guard case .hostPort(let host, _) = connection.endpoint, host == .ipv4(.loopback) else { return connection.cancel() }
            connection.start(queue: queue)
            Task { await self.serve(StreamConnection(connection)) }
        }
        listener.start(queue: queue)
    }

    private func fail(_ error: Error) {
        let (waiting, listener) = state.withLock { state -> ([CheckedContinuation<UInt16, Error>], NWListener?) in
            let pending = (state.starting, state.listener)
            state.starting = []
            state.listener = nil
            state.port = nil
            return pending
        }
        listener?.cancel()
        waiting.forEach { $0.resume(throwing: error) }
    }

    // MARK: - Requests

    package struct Request: Equatable, Sendable {
        package var method: String
        package var token: String
        package var range: ByteRange?
        package var keepAlive: Bool
    }

    package enum ByteRange: Equatable, Sendable {
        case from(Int64, through: Int64?)
        case suffix(Int64)

        /// The bytes asked for in a file of `size`, or nil when none of them is in it.
        package func resolved(in size: Int64) -> ClosedRange<Int64>? {
            guard size > 0 else { return nil }
            switch self {
            case .from(let start, let end):
                guard start < size else { return nil }
                let last = min(end ?? size - 1, size - 1)
                return last >= start ? start...last : nil
            case .suffix(let count):
                guard count > 0 else { return nil }
                return max(0, size - count)...(size - 1)
            }
        }
    }

    /// The request line and headers, as a player sends them. Only a single byte range is understood (the first of
    /// several is used), which is all AVFoundation, VLC and mpv ask for.
    package static func parse(_ header: Data) -> Request? {
        guard let text = String(data: header, encoding: .utf8) ?? String(data: header, encoding: .isoLatin1) else { return nil }
        let lines = text.components(separatedBy: "\r\n")
        let start = lines[0].split(separator: " ")
        guard start.count == 3, start[2].hasPrefix("HTTP/1.") else { return nil }
        let parts = start[1].split(separator: "/", omittingEmptySubsequences: true)
        guard let token = parts.first else { return nil }
        var request = Request(method: String(start[0]), token: String(token), range: nil, keepAlive: start[2] == "HTTP/1.1")
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            switch name {
            case "connection":
                let lower = value.lowercased()
                if lower.contains("close") { request.keepAlive = false } else if lower.contains("keep-alive") { request.keepAlive = true }
            case "range":
                guard value.lowercased().hasPrefix("bytes=") else { continue }
                let first = value.dropFirst(6).split(separator: ",").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
                guard let dash = first.firstIndex(of: "-") else { continue }
                let from = first[..<dash], to = first[first.index(after: dash)...]
                if from.isEmpty, let count = Int64(to) { request.range = .suffix(count) }
                else if let start = Int64(from), start >= 0 {
                    let end = to.isEmpty ? nil : Int64(to)
                    if to.isEmpty || (end.map { $0 >= start } ?? false) { request.range = .from(start, through: end) }
                }
            default: break
            }
        }
        return request
    }

    private func serve(_ connection: StreamConnection) async {
        defer { connection.close() }
        while let header = try? await connection.readHeader(limit: Self.maxHeader) {
            guard let request = Self.parse(header) else {
                try? await connection.send(Self.head(400, [:], keepAlive: false))
                return
            }
            let entry = state.withLock { $0.entries[request.token] }
            guard let entry, entry.source.isAlive, Date().timeIntervalSince(entry.added) < Self.lifetime else {
                try? await connection.send(Self.head(404, ["Content-Length": "0"], keepAlive: false))
                return
            }
            guard request.method == "GET" || request.method == "HEAD" else {
                try? await connection.send(Self.head(405, ["Allow": "GET, HEAD", "Content-Length": "0"], keepAlive: false))
                return
            }
            let size = entry.info.size
            var headers = ["Content-Type": entry.mime, "Accept-Ranges": "bytes"]
            let status: Int
            let bytes: ClosedRange<Int64>?
            if let asked = request.range {
                guard let range = asked.resolved(in: size) else {
                    headers["Content-Range"] = "bytes */\(size)"
                    headers["Content-Length"] = "0"
                    guard (try? await connection.send(Self.head(416, headers, keepAlive: request.keepAlive))) != nil, request.keepAlive else { return }
                    continue
                }
                status = 206
                bytes = range
                headers["Content-Range"] = "bytes \(range.lowerBound)-\(range.upperBound)/\(size)"
            } else {
                status = 200
                bytes = size > 0 ? 0...(size - 1) : nil
            }
            headers["Content-Length"] = String(bytes.map { $0.upperBound - $0.lowerBound + 1 } ?? 0)
            do {
                if request.method == "HEAD" || bytes == nil {
                    try await connection.send(Self.head(status, headers, keepAlive: request.keepAlive))
                } else if let bytes {
                    // Ask the server first: a failure can still be answered with a status instead of a cut stream.
                    let stream: RemoteByteStream
                    do { stream = try await entry.source.read(entry.path, range: bytes, info: entry.info) }
                    catch {
                        try? await connection.send(Self.head(502, ["Content-Length": "0"], keepAlive: false))
                        return
                    }
                    do {
                        try await connection.send(Self.head(status, headers, keepAlive: request.keepAlive))
                        while let chunk = try await stream.next() { try await connection.send(chunk) }
                    } catch {
                        stream.cancel()
                        return
                    }
                }
            } catch { return }
            if !request.keepAlive { return }
        }
    }

    static func head(_ status: Int, _ headers: [String: String], keepAlive: Bool) -> Data {
        let reason = [200: "OK", 206: "Partial Content", 400: "Bad Request", 404: "Not Found", 405: "Method Not Allowed",
                      416: "Range Not Satisfiable", 502: "Bad Gateway"][status] ?? "Error"
        var text = "HTTP/1.1 \(status) \(reason)\r\n"
        for (name, value) in headers.sorted(by: { $0.key < $1.key }) { text += "\(name): \(value)\r\n" }
        text += "Cache-Control: no-store\r\nConnection: \(keepAlive ? "keep-alive" : "close")\r\n\r\n"
        return Data(text.utf8)
    }
}

/// One player connection: what it sent past the last request, and sends that wait until they're taken.
nonisolated final class StreamConnection: @unchecked Sendable {
    private let connection: NWConnection
    private var pending = Data()

    init(_ connection: NWConnection) { self.connection = connection }

    func close() { connection.cancel() }

    /// Everything up to the blank line ending a request's headers; nil when the player is done.
    func readHeader(limit: Int) async throws -> Data? {
        let end = Data("\r\n\r\n".utf8)
        while true {
            if let found = pending.range(of: end) {
                let header = pending[..<found.lowerBound]
                pending = Data(pending[found.upperBound...])
                return Data(header)
            }
            guard pending.count < limit else { throw POSIXError(.EMSGSIZE) }
            guard let more = try await receive() else { return nil }
            pending.append(more)
        }
    }

    private func receive() async throws -> Data? {
        try await withCheckedThrowingContinuation { (waiting: CheckedContinuation<Data?, Error>) in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 64 << 10) { data, _, complete, error in
                if let error { return waiting.resume(throwing: error) }
                if let data, !data.isEmpty { return waiting.resume(returning: data) }
                waiting.resume(returning: complete ? nil : Data())
            }
        }
    }

    func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (waiting: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { waiting.resume(throwing: error) } else { waiting.resume() }
            })
        }
    }
}
