import Foundation
import Synchronization

/// A WebDAV server spoken to directly over HTTP(S), instead of through macOS's mounted `webdavfs`.
///
/// A mounted share answers every `stat`, extended attribute and Finder-info read with its own request, one after
/// another, so a folder of a few hundred files costs thousands of round trips. Here a folder is one `PROPFIND`
/// (`Depth: 1`) asking only for what a listing shows, and requests share a small pool of kept-alive connections.
nonisolated final class WebDAVBackend: RemoteBackend, RemoteStreamSource {
    /// The most a listing answer is read to (a folder of ~100,000 items).
    static let maxListing = 64 << 20

    private let base: URLComponents
    let session: URLSession
    private let authorization: String?
    private let closed = StopFlag()

    /// `configuration`: tests answer requests themselves.
    init(server: RemoteServer, password: String?, configuration: URLSessionConfiguration = .ephemeral) throws {
        guard server.kind == .webdav, server.validate() == nil else { throw RemoteError.unknownServer }
        var components = URLComponents()
        components.scheme = server.plainHTTP == true ? "http" : "https"
        components.host = server.host
        components.port = server.port
        guard components.url != nil else { throw RemoteError.unknownServer }
        base = components
        if let user = server.user, !user.isEmpty {
            guard let password, !password.isEmpty else { throw RemoteError.refused(String(localized: "Enter the server password.")) }
            authorization = "Basic " + Data("\(user):\(password)".utf8).base64EncodedString()
            basePath = Self.trimmed(server.path ?? "/")
            credential = URLCredential(user: user, password: password, persistence: .forSession)
        } else {
            authorization = nil
            basePath = Self.trimmed(server.path ?? "/")
            credential = nil
        }
        configuration.timeoutIntervalForRequest = 60
        configuration.httpMaximumConnectionsPerHost = 6
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        // Kept in memory for this connection only: servers such as Nextcloud answer a session cookie much faster than
        // a password checked again on every request.
        configuration.httpCookieAcceptPolicy = .onlyFromMainDocumentDomain
        configuration.httpShouldSetCookies = true
        let host = server.host.lowercased(), port = server.port, scheme = components.scheme ?? "https"
        session = URLSession(configuration: configuration,
                             delegate: WebDAVSessionDelegate(credential: credential, scheme: scheme, host: host, port: port),
                             delegateQueue: nil)
    }

    private let basePath: String
    private let credential: URLCredential?

    deinit { session.invalidateAndCancel() }

    var isAlive: Bool { !closed.isSet }
    /// Ends what's under way. The session itself goes with this object: a request made in one already invalidated
    /// raises an exception, and a change's next step can be about to make one.
    func close() {
        closed.set()
        session.getAllTasks { $0.forEach { $0.cancel() } }
    }

    func home() async throws -> String { "/" }

    // MARK: - Addresses

    /// "/" or "/a/b", never ending in "/".
    private static func trimmed(_ path: String) -> String {
        var path = path.hasPrefix("/") ? path : "/" + path
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return path
    }

    /// The server path `path` (Strata's, "/" at the share's top) as the share's own, decoded.
    func serverPath(_ path: String) throws -> String {
        let parts = try Self.components(path)
        let joined = parts.joined(separator: "/")
        if basePath == "/" { return "/" + joined }
        return joined.isEmpty ? basePath : basePath + "/" + joined
    }

    static func components(_ path: String) throws -> [String] {
        guard path.hasPrefix("/"), RemoteServer.isValidPath(path) else { throw POSIXError(.EINVAL) }
        let parts = path.split(separator: "/").map(String.init)
        guard parts.allSatisfy(ContainerCopies.isSafeName) else { throw POSIXError(.EINVAL) }
        return parts
    }

    /// The address of `path`; a folder's ends in "/", as WebDAV asks for collections.
    func url(_ path: String, folder: Bool) throws -> URL {
        let full = try serverPath(path)
        var components = base
        let encoded = full.split(separator: "/").map { Self.encode(String($0)) }.joined(separator: "/")
        components.percentEncodedPath = "/" + encoded + (folder && !encoded.isEmpty ? "/" : "")
        guard let url = components.url else { throw POSIXError(.EINVAL) }
        return url
    }

    private static let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~!$&'()*+,;=:@")

    static func encode(_ name: String) -> String {
        name.addingPercentEncoding(withAllowedCharacters: unreserved) ?? name
    }

    func request(_ method: String, _ url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        // Sent up front, so a request doesn't first come back 401 just to learn the server wants a password.
        if let authorization { request.setValue(authorization, forHTTPHeaderField: "Authorization") }
        return request
    }

    // MARK: - Reading

    static let propfindBody = Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <d:propfind xmlns:d="DAV:"><d:prop><d:resourcetype/><d:getcontentlength/><d:getlastmodified/><d:getetag/></d:prop></d:propfind>
        """.utf8)

    private func propfind(_ path: String, depth: Int, folder: Bool) async throws -> (Data, HTTPURLResponse) {
        guard isAlive else { throw CancellationError() }
        var request = request("PROPFIND", try url(path, folder: folder))
        request.setValue(String(depth), forHTTPHeaderField: "Depth")
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = Self.propfindBody
        return try await body(for: request, maximum: Self.maxListing)
    }

    func body(for request: URLRequest, maximum: Int) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw WebDAVError.badResponse }
        guard data.count <= maximum else { throw WebDAVError.badResponse }
        return (data, http)
    }

    @concurrent func list(_ path: String) async throws -> [ListedEntry] {
        let (data, response) = try await propfind(path, depth: 1, folder: true)
        try Self.check(response)
        let folder = try serverPath(path)
        let entries = try WebDAVListing.entries(data, folder: folder, relativeTo: base.url)
        try Task.checkCancellation()
        return entries
    }

    func kind(of path: String) async throws -> RemoteItemKind? {
        if path == "/" { return .folder }
        return try await item(path).map { $0.isCollection ? .folder : .file }
    }

    /// What's at `path` now, or nil. An answer about something else is no proof that the name is free.
    func item(_ path: String) async throws -> WebDAVListing.Item? {
        let (data, response) = try await propfind(path, depth: 0, folder: false)
        if response.statusCode == 404 { return nil }
        try Self.check(response)
        let items = try WebDAVListing.parse(data, relativeTo: base.url)
        guard !items.isEmpty else { return nil }
        let asked = try serverPath(path)
        guard let item = items.first(where: { $0.path == asked }) else { throw WebDAVError.badResponse }
        return item
    }

    @concurrent func download(_ path: String, to destination: URL, limit: Int64, progress: @escaping @Sendable (Int64) -> Void, stop: StopFlag) async throws {
        guard isAlive else { throw CancellationError() }
        let request = request("GET", try url(path, folder: false))
        let parent = try ChosenFile.openDirectory(destination.deletingLastPathComponent().path)
        defer { Darwin.close(parent) }
        let name = destination.lastPathComponent
        guard ContainerCopies.isSafeName(name) else { throw POSIXError(.EINVAL) }
        let descriptor = openat(parent, name, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        do {
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else { throw WebDAVError.badResponse }
            try Self.check(http)
            if http.expectedContentLength > limit { throw S3Error.changed }
            var buffer = Data()
            buffer.reserveCapacity(Self.chunk)
            var total: Int64 = 0
            func flush() throws {
                let (next, overflow) = total.addingReportingOverflow(Int64(buffer.count))
                guard !overflow, next <= limit else { throw S3Error.changed }
                try file.write(contentsOf: buffer)
                total = next
                buffer.removeAll(keepingCapacity: true)
                progress(total)
            }
            for try await byte in bytes {
                buffer.append(byte)
                if buffer.count >= Self.chunk {
                    try Task.checkCancellation()
                    guard !stop.isSet, isAlive else { throw CancellationError() }
                    try flush()
                }
            }
            try Task.checkCancellation()
            guard !stop.isSet, isAlive else { throw CancellationError() }
            try flush()
        } catch {
            ChosenFile.removeCreatedEntry(descriptor, named: name, in: parent)
            throw error
        }
    }

    private static let chunk = 256 * 1024

    // MARK: - Streaming

    func streamInfo(_ path: String) async throws -> RemoteStreamInfo {
        let (data, response) = try await propfind(path, depth: 0, folder: false)
        try Self.check(response)
        guard let item = try WebDAVListing.parse(data, relativeTo: base.url).first, !item.isCollection else { throw POSIXError(.EISDIR) }
        return RemoteStreamInfo(size: ListedEntry.saneSize(item.size), etag: item.strongTag)
    }

    /// As MediaChips reads a NAS file: `Range: bytes=start-end`, uncompressed, `If-Match` the version first seen.
    /// A server that ignores the range only passes when it sends exactly the whole small file asked for.
    func read(_ path: String, range: ClosedRange<Int64>, info: RemoteStreamInfo) async throws -> RemoteByteStream {
        guard isAlive else { throw CancellationError() }
        guard range.lowerBound >= 0, range.upperBound < info.size else { throw WebDAVError.status(416) }
        var request = request("GET", try url(path, folder: false))
        request.setValue("bytes=\(range.lowerBound)-\(range.upperBound)", forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let etag = info.etag { request.setValue(etag, forHTTPHeaderField: "If-Match") }
        let expected = range.upperBound - range.lowerBound + 1
        return try await RemoteByteStream.start(session.dataTask(with: request), limit: expected) { response in
            if response.statusCode == 412 { throw POSIXError(.ESTALE) }
            try Self.check(response)
            if let encoding = response.value(forHTTPHeaderField: "Content-Encoding"), encoding.lowercased() != "identity" {
                throw WebDAVError.badResponse
            }
            let fullFile = response.statusCode == 200 && range.lowerBound == 0 && response.expectedContentLength == expected
            guard fullFile || (response.statusCode == 206 && Self.contentRange(response).map { $0 == (range.lowerBound, range.upperBound, info.size) } == true) else {
                throw WebDAVError.badResponse
            }
        }
    }

    /// "bytes 0-99/1234" → (0, 99, 1234).
    static func contentRange(_ response: HTTPURLResponse) -> (Int64, Int64, Int64)? {
        guard let value = response.value(forHTTPHeaderField: "Content-Range"), value.hasPrefix("bytes ") else { return nil }
        let parts = value.dropFirst(6).split(whereSeparator: { $0 == "-" || $0 == "/" })
        guard parts.count == 3, let start = Int64(parts[0]), let end = Int64(parts[1]), let size = Int64(parts[2]) else { return nil }
        return (start, end, size)
    }

    static func check(_ response: HTTPURLResponse) throws { try check(status: response.statusCode) }

    static func check(status: Int) throws {
        switch status {
        case 200..<300: return
        case 401: throw WebDAVError.login
        case 403: throw WebDAVError.forbidden
        case 404, 410: throw POSIXError(.ENOENT)
        case 412: throw WebDAVError.changed
        default: throw WebDAVError.status(status)
        }
    }
}

package nonisolated enum WebDAVError: Error, LocalizedError, Equatable {
    case login, forbidden, badResponse, changed
    case status(Int)

    package var errorDescription: String? {
        switch self {
        case .login: String(localized: "The server didn’t accept the name or password.")
        case .forbidden: String(localized: "The server doesn’t allow that (permission denied).")
        case .badResponse, .status: String(localized: "The WebDAV server answered \(code).", comment: "An HTTP status code")
        case .changed: String(localized: "It changed on the server while it was being read. Reload the folder and try again.")
        }
    }

    private var code: Int {
        if case .status(let code) = self { return code }
        return 0
    }
}

/// Answers a server's request for a login once, with the saved one, and only for this server. A redirect is followed
/// only to the same server, so the login never goes anywhere else.
nonisolated private final class WebDAVSessionDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    private let credential: URLCredential?
    private let scheme: String
    private let host: String
    private let port: Int?
    private let redirects = RedirectCount()

    init(credential: URLCredential?, scheme: String, host: String, port: Int?) {
        self.credential = credential
        self.scheme = scheme
        self.host = host
        self.port = port
    }

    private func isSameServer(_ url: URL?) -> Bool {
        guard let url else { return false }
        return url.scheme?.lowercased() == scheme && url.host?.lowercased() == host && url.port == port
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let method = challenge.protectionSpace.authenticationMethod
        guard [NSURLAuthenticationMethodHTTPBasic, NSURLAuthenticationMethodHTTPDigest, NSURLAuthenticationMethodNTLM].contains(method) else {
            return completionHandler(.performDefaultHandling, nil)
        }
        guard let credential, challenge.previousFailureCount == 0, isSameServer(task.currentRequest?.url) else {
            return completionHandler(.rejectProtectionSpace, nil)
        }
        completionHandler(.useCredential, credential)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        let method = task.originalRequest?.httpMethod ?? "GET"
        let allowed = ["GET", "PROPFIND"].contains(method) && request.httpMethod == method && isSameServer(request.url)
            && redirects.add(task.taskIdentifier) <= 3
        completionHandler(allowed ? request : nil)
    }
}

/// Reads a `207 Multi-Status` answer to `PROPFIND`.
package nonisolated enum WebDAVListing {
    package struct Item: Equatable, Sendable {
        /// The item's path on the server, decoded, never ending in "/" (but "/" itself).
        package var path: String
        package var isCollection = false
        package var size: Int64 = 0
        package var modified: Date?
        package var etag: String?

        /// A weak tag (W/"…") can't hold a request to one version.
        var strongTag: String? { etag.flatMap { $0.hasPrefix("W/") || $0.isEmpty ? nil : $0 } }
    }

    /// The items directly inside `folder` (a decoded server path), never `folder` itself. Names that can't be a file's
    /// name on this Mac are left out.
    package static func entries(_ data: Data, folder: String, relativeTo base: URL?) throws -> [ListedEntry] {
        let items = try parse(data, relativeTo: base)
        let folder = normalized(folder)
        let children = items.filter { $0.path != folder && parent(of: $0.path) == folder }
        var seen = Set<String>()
        return children.compactMap { item in
            let name = String(item.path.split(separator: "/").last ?? "")
            guard ContainerCopies.isSafeName(name), seen.insert(name).inserted else { return nil }
            return ListedEntry(name: name, kind: item.isCollection ? .directory : .file,
                               size: item.isCollection ? 0 : ListedEntry.saneSize(item.size),
                               mode: item.isCollection ? 0o755 : 0o644, modified: item.modified, linkTarget: "")
        }
    }

    package static func parse(_ data: Data, relativeTo base: URL?) throws -> [Item] {
        let reader = try read(data, relativeTo: base)
        guard !reader.foreign else { throw WebDAVError.badResponse }
        return reader.items
    }

    /// The first status in an answer to a change that isn't a success. 424 only says that another item's failure
    /// stopped this one, so it counts only when nothing else is given.
    static func failure(_ data: Data) throws -> Int? {
        let failures = try read(data, relativeTo: nil).failures
        return failures.first { $0 != 424 } ?? failures.first
    }

    private static func read(_ data: Data, relativeTo base: URL?) throws -> MultiStatusReader {
        // As MediaChips does: a listing never needs a document type or entities, so one that has them isn't read.
        if let head = String(data: data.prefix(4096), encoding: .utf8)?.uppercased(), head.contains("<!DOCTYPE") || head.contains("<!ENTITY") {
            throw WebDAVError.badResponse
        }
        let reader = MultiStatusReader(base: base)
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.delegate = reader
        guard parser.parse(), reader.sawMultiStatus else { throw WebDAVError.badResponse }
        return reader
    }

    static func normalized(_ path: String) -> String {
        var path = path.isEmpty ? "/" : path
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return path
    }

    static func parent(of path: String) -> String {
        guard let slash = path.lastIndex(of: "/"), slash != path.startIndex else { return "/" }
        return String(path[..<slash])
    }

    /// "Sun, 06 Nov 1994 08:49:37 GMT", as RFC 1123 (and WebDAV) writes dates.
    static func date(_ text: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        for format in ["EEE, dd MMM yyyy HH:mm:ss zzz", "EEEE, dd-MMM-yy HH:mm:ss zzz", "EEE MMM d HH:mm:ss yyyy"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: text) { return date }
        }
        return ISO8601DateFormatter().date(from: text)
    }

    private final class MultiStatusReader: NSObject, XMLParserDelegate {
        let base: URL?
        var items: [Item] = []
        var sawMultiStatus = false
        /// The statuses of items the server didn't succeed with.
        var failures: [Int] = []
        /// An item on another server, or with a user, query or fragment in its address: the answer isn't trusted.
        var foreign = false
        private var text = ""
        private var href: String?
        private var responseStatusOK = true
        /// Properties of the propstat being read, applied only if its status is 200.
        private var pending = Item(path: "")
        private var found = Item(path: "")
        private var propstatOK = false
        private var inPropstat = false
        private var inResourceType = false

        init(base: URL?) { self.base = base }

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                    attributes: [String: String] = [:]) {
            text = ""
            guard namespaceURI == "DAV:" else { return }
            switch name {
            case "multistatus": sawMultiStatus = true
            case "response":
                href = nil
                responseStatusOK = true
                found = Item(path: "")
            case "propstat":
                inPropstat = true
                propstatOK = false
                pending = Item(path: "")
            case "resourcetype": inResourceType = true
            case "collection" where inResourceType: pending.isCollection = true
            default: break
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if text.utf8.count < 8192 { text += string }
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            guard namespaceURI == "DAV:" else { return }
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            switch name {
            case "href" where !inPropstat: href = value
            case "resourcetype": inResourceType = false
            case "getcontentlength": pending.size = Int64(value) ?? 0
            case "getlastmodified": pending.modified = WebDAVListing.date(value)
            case "getetag": pending.etag = value
            case "status":
                let code = value.split(separator: " ").dropFirst().first.flatMap { Int($0) } ?? 0
                let ok = (200..<300).contains(code)
                if inPropstat { propstatOK = ok } else { responseStatusOK = ok }
                if !ok, !inPropstat { failures.append(code) }
            case "propstat":
                inPropstat = false
                if propstatOK {
                    if pending.isCollection { found.isCollection = true }
                    if pending.size != 0 { found.size = pending.size }
                    if pending.modified != nil { found.modified = pending.modified }
                    if pending.etag != nil { found.etag = pending.etag }
                }
            case "response":
                if responseStatusOK, let href, let path = decodedPath(href) {
                    found.path = path
                    items.append(found)
                }
            default: break
            }
            text = ""
        }

        private func decodedPath(_ href: String) -> String? {
            guard let url = URL(string: href, relativeTo: base)?.absoluteURL else { foreign = true; return nil }
            if let base, url.scheme?.lowercased() != base.scheme?.lowercased() || url.host?.lowercased() != base.host?.lowercased()
                || url.port != base.port || url.user != nil || url.query != nil || url.fragment != nil {
                foreign = true
                return nil
            }
            let parts = url.path(percentEncoded: false).split(separator: "/").map(String.init)
            guard parts.allSatisfy(ContainerCopies.isSafeName) else { return nil }
            return "/" + parts.joined(separator: "/")
        }
    }
}

nonisolated private final class RedirectCount: Sendable {
    private let counts = Mutex<[Int: Int]>([:])
    /// How many redirects this request has followed, this one included.
    func add(_ task: Int) -> Int {
        counts.withLock { counts in
            if counts.count > 1000 { counts.removeAll() }
            counts[task, default: 0] += 1
            return counts[task]!
        }
    }
}
