import Foundation
import Synchronization
import Testing
@testable import StrataConnections
@testable import StrataFiles

/// A WebDAV server in memory, reached through the real backend's requests. It keeps to the protocol where that is
/// dangerous: deleting a folder takes all it holds, and a move with `Overwrite: T` deletes what's at its destination.
nonisolated final class WebDAVVolume: Sendable {
    enum Node: Equatable { case folder, file(String) }
    enum Reply { case perform, answer(Int, String = ""), performThenDrop, redirect(String) }
    struct Change: Equatable { let method: String, path: String, overwrite: String? }

    private struct State {
        var nodes: [String: Node]
        var versions: [String: Int] = [:]
        var nextVersion = 1
        var changes: [Change] = []
    }

    static let top = "/dav"
    private static let volumes = Mutex<[String: WebDAVVolume]>([:])
    private let host = UUID().uuidString.lowercased() + ".fixture.invalid"
    private let state: Mutex<State>
    private let onChange: @Sendable (WebDAVVolume, Change) -> Reply

    static let entries: [String: Node] = [
        "/": .folder, "/a": .file("old"), "/ab": .file("other"), "/a.txt": .file("text"),
        "/docs": .folder, "/docs/a": .file("inside"), "/docs2": .folder, "/docs2/a": .file("outside"),
    ]

    /// `onChange` sees each change before it's made and may answer in its place.
    init(_ entries: [String: Node] = entries, onChange: @escaping @Sendable (WebDAVVolume, Change) -> Reply = { _, _ in .perform }) {
        state = Mutex(State(nodes: entries))
        self.onChange = onChange
        Self.volumes.withLock { $0[host] = self }
    }

    var contents: [String: Node] { state.withLock { $0.nodes } }
    var changes: [Change] { state.withLock { $0.changes } }

    /// Someone else's change, made on the server directly.
    func put(_ node: Node?, at path: String) {
        state.withLock { Self.set(node, at: path, in: &$0) }
    }

    @MainActor func server() throws -> RemoteServer {
        try .webdavProfile(address: "https://me@\(host)\(Self.top)/", name: "Fixture", editing: nil)
    }

    @MainActor func backend() throws -> WebDAVBackend {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Requests.self]
        return try WebDAVBackend(server: server(), password: "fixture", configuration: configuration)
    }

    private static func set(_ node: Node?, at path: String, in state: inout State) {
        state.nodes[path] = node
        state.versions[path] = state.nextVersion
        state.nextVersion += 1
    }

    private static func tag(_ path: String, _ state: State) -> String { "\"v\(state.versions[path] ?? 0)\"" }

    private static func tree(_ path: String, _ state: State) -> [String] {
        state.nodes.keys.filter { $0 == path || $0.hasPrefix(path + "/") }
    }

    private static func path(_ url: URL?) -> String {
        let path = String((url?.path(percentEncoded: false) ?? "").dropFirst(top.count))
        return path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path.isEmpty ? "/" : path
    }

    private enum Outcome { case response(Int, Data), dropped, redirected(String) }

    private func answer(_ request: URLRequest, body: Data) -> Outcome {
        let path = Self.path(request.url), method = request.httpMethod ?? ""
        if method == "PROPFIND" {
            let (status, data) = listing(path, depth: request.value(forHTTPHeaderField: "Depth") ?? "")
            return .response(status, data)
        }
        let change = Change(method: method, path: path, overwrite: request.value(forHTTPHeaderField: "Overwrite"))
        state.withLock { $0.changes.append(change) }
        switch onChange(self, change) {
        case .perform: return .response(perform(change, request, body), Data())
        case .answer(let status, let text): return .response(status, Data(text.utf8))
        case .performThenDrop:
            _ = perform(change, request, body)
            return .dropped
        case .redirect(let path): return .redirected(path)
        }
    }

    private func perform(_ change: Change, _ request: URLRequest, _ body: Data) -> Int {
        state.withLock { state in
            let path = change.path
            if let tag = request.value(forHTTPHeaderField: "If-Match"), tag != Self.tag(path, state) { return 412 }
            switch change.method {
            case "MKCOL":
                guard state.nodes[path] == nil else { return 405 }
                guard state.nodes[RemotePath.parent(path)] == .folder else { return 409 }
                Self.set(.folder, at: path, in: &state)
            case "PUT":
                guard state.nodes[path] != .folder else { return 405 }
                Self.set(.file(String(decoding: body, as: UTF8.self)), at: path, in: &state)
            case "DELETE":
                guard state.nodes[path] != nil else { return 404 }
                for item in Self.tree(path, state) { state.nodes[item] = nil }
            case "MOVE":
                guard state.nodes[path] != nil else { return 404 }
                let destination = Self.path(request.value(forHTTPHeaderField: "Destination").flatMap(URL.init(string:)))
                if state.nodes[destination] != nil {
                    guard change.overwrite != "F" else { return 412 }
                    for item in Self.tree(destination, state) { state.nodes[item] = nil }
                }
                for item in Self.tree(path, state) {
                    let landed = destination + item.dropFirst(path.count)
                    state.nodes[landed] = state.nodes.removeValue(forKey: item)
                    state.versions[landed] = state.versions[item]
                }
            default: return 501
            }
            return 201
        }
    }

    private func listing(_ path: String, depth: String) -> (Int, Data) {
        state.withLock { state in
            guard state.nodes[path] != nil else { return (404, Data()) }
            let shown = state.nodes.filter { $0.key == path || (depth == "1" && $0.key != "/" && RemotePath.parent($0.key) == path) }
            let items = shown.map { item, node in
                let address = Self.top + item.split(separator: "/").map { "/" + WebDAVBackend.encode(String($0)) }.joined()
                let facts = switch node {
                case .folder: "<d:resourcetype><d:collection/></d:resourcetype>"
                case .file(let text): """
                    <d:resourcetype/><d:getcontentlength>\(text.utf8.count)</d:getcontentlength><d:getetag>\(Self.tag(item, state))</d:getetag>
                    """
                }
                return "<d:response><d:href>\(address)</d:href><d:propstat><d:prop>\(facts)</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>"
            }
            return (207, Data("<d:multistatus xmlns:d=\"DAV:\">\(items.joined())</d:multistatus>".utf8))
        }
    }

    private final class Requests: URLProtocol, @unchecked Sendable {
        private static func volume(_ request: URLRequest) -> WebDAVVolume? {
            request.url?.host.flatMap { host in volumes.withLock { $0[host] } }
        }
        override class func canInit(with request: URLRequest) -> Bool { volume(request) != nil }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}
        override func startLoading() {
            var body = request.httpBody ?? Data()
            if let stream = request.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var buffer = [UInt8](repeating: 0, count: 4096)
                while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { body.append(buffer, count: count) }
            }
            guard let url = request.url, let outcome = Self.volume(request)?.answer(request, body: body) else { return }
            let status: Int, data: Data
            switch outcome {
            case .dropped:
                client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
                return
            case .redirected(let path):
                var next = request
                next.url = URL(string: WebDAVVolume.top + path, relativeTo: url)?.absoluteURL
                let response = HTTPURLResponse(url: url, statusCode: 307, httpVersion: "HTTP/1.1", headerFields: ["Location": next.url!.absoluteString])!
                client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: response)
                (status, data) = (307, Data())
            case .response(let code, let body): (status, data) = (code, body)
            }
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: [:])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }
    }
}
