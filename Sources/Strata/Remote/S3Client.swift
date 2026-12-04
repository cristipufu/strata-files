import CryptoKit
import CNativeReaders
import Foundation
import Synchronization

package nonisolated struct S3Credentials: Sendable, Equatable {
    package var accessKeyID: String
    package var secretAccessKey: String
    /// For temporary credentials.
    package var sessionToken: String?
}

/// A key in a bucket listing: an object, or a "folder" (a common prefix ending in "/").
package nonisolated struct S3Item: Sendable, Equatable {
    package let key: String
    package let size: Int64
    package let modified: Date?
    package let isFolder: Bool
}

package nonisolated enum S3Error: Error, Equatable, LocalizedError {
    /// The service said no: its error code (AccessDenied, NoSuchKey, SignatureDoesNotMatch…) and message.
    case service(status: Int, code: String, message: String)
    case badResponse
    case tooLarge
    case insecure
    /// More came than was listed (the object changed, or the service won't stop).
    case changed

    package var errorDescription: String? {
        switch self {
        case .service(let status, let code, let message):
            switch code {
            case "AccessDenied": String(localized: "The bucket doesn’t allow that with this access key.")
            case "NoSuchKey": String(localized: "It isn’t in the bucket anymore.")
            case "NoSuchBucket": String(localized: "There’s no such bucket at this address.")
            case "SignatureDoesNotMatch", "InvalidAccessKeyId": String(localized: "The access key or its secret isn’t right.")
            default: message.isEmpty ? String(localized: "The storage service answered \(status) (\(code)).", comment: "An HTTP status and an error code")
                : String(message.prefix(300))
            }
        case .badResponse: String(localized: "The storage service sent something Strata doesn’t understand.")
        case .tooLarge: CocoaError(.fileReadTooLarge).localizedDescription
        case .insecure: String(localized: "Strata only sends credentials over a secure (https) connection.")
        case .changed: String(localized: "It changed in the bucket while it was being read. Reload the folder and try again.")
        }
    }
}

/// AWS Signature Version 4 for S3: what every request carries. Pure, so it's checked against AWS's own examples.
package nonisolated enum S3Signer {
    package static let emptyHash = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
    package static let unsignedPayload = "UNSIGNED-PAYLOAD"

    /// Every character but the unreserved ones percent-encoded (and "/" too, unless `keepSlash`), as SigV4 wants.
    package static func encode(_ text: String, keepSlash: Bool) -> String {
        var allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        if keepSlash { allowed.insert("/") }
        return text.addingPercentEncoding(withAllowedCharacters: allowed) ?? text
    }

    /// The headers to add: x-amz-date, x-amz-content-sha256, the session token if any, and Authorization. `path` is
    /// already encoded; `query` pairs aren't.
    package static func sign(method: String, host: String, path: String, query: [(String, String)], headers: [String: String],
                     payloadHash: String, credentials: S3Credentials, region: String, date: Date) -> [String: String] {
        let amzDate = timestamp(date)
        let day = String(amzDate.prefix(8))

        var signed = headers.reduce(into: [String: String]()) { $0[$1.key.lowercased()] = $1.value.trimmingCharacters(in: .whitespaces) }
        signed["host"] = host
        signed["x-amz-date"] = amzDate
        signed["x-amz-content-sha256"] = payloadHash
        if let token = credentials.sessionToken { signed["x-amz-security-token"] = token }
        let names = signed.keys.sorted()
        let canonicalHeaders = names.map { "\($0):\(signed[$0] ?? "")\n" }.joined()
        let signedHeaders = names.joined(separator: ";")
        let canonicalQuery = canonicalQuery(query)
        let canonicalRequest = [method, path, canonicalQuery, canonicalHeaders, signedHeaders, payloadHash].joined(separator: "\n")
        let scope = "\(day)/\(region)/s3/aws4_request"
        let signature = signature(request: canonicalRequest, credentials: credentials, region: region, timestamp: amzDate, scope: scope)

        var result = ["x-amz-date": amzDate, "x-amz-content-sha256": payloadHash,
                      "Authorization": "AWS4-HMAC-SHA256 Credential=\(credentials.accessKeyID)/\(scope), SignedHeaders=\(signedHeaders), Signature=\(signature)"]
        if let token = credentials.sessionToken { result["x-amz-security-token"] = token }
        return result
    }

    private static func timestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        return formatter.string(from: date)
    }

    static func canonicalQuery(_ query: [(String, String)]) -> String {
        let encodedQuery: [(name: String, value: String)] = query.map { pair in
            (encode(pair.0, keepSlash: false), encode(pair.1, keepSlash: false))
        }
        let sortedQuery = encodedQuery.sorted { a, b in a.name != b.name ? a.name < b.name : a.value < b.value }
        return sortedQuery.map { "\($0.name)=\($0.value)" }.joined(separator: "&")
    }

    private static func signature(request canonicalRequest: String, credentials: S3Credentials, region: String,
                                  timestamp amzDate: String, scope: String) -> String {
        let day = String(amzDate.prefix(8))
        let stringToSign = ["AWS4-HMAC-SHA256", amzDate, scope, hex(SHA256.hash(data: Data(canonicalRequest.utf8)))].joined(separator: "\n")

        func hmac(_ key: Data, _ message: String) -> Data {
            Data(HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: SymmetricKey(data: key)))
        }
        let signingKey = hmac(hmac(hmac(hmac(Data("AWS4\(credentials.secretAccessKey)".utf8), day), region), "s3"), "aws4_request")
        return hmac(signingKey, stringToSign).map { String(format: "%02x", $0) }.joined()
    }

    static func downloadQuery(host: String, path: String, credentials: S3Credentials, region: String,
                              date: Date, expires: Int) throws -> String {
        guard (1...604_800).contains(expires) else { throw S3Error.badResponse }
        let time = timestamp(date)
        let scope = "\(time.prefix(8))/\(region)/s3/aws4_request"
        var fields = [("X-Amz-Algorithm", "AWS4-HMAC-SHA256"), ("X-Amz-Credential", credentials.accessKeyID + "/" + scope),
                      ("X-Amz-Date", time), ("X-Amz-Expires", String(expires)), ("X-Amz-SignedHeaders", "host")]
        if let token = credentials.sessionToken { fields.append(("X-Amz-Security-Token", token)) }
        let query = canonicalQuery(fields)
        let request = ["GET", path, query, "host:\(host)\n", "host", unsignedPayload].joined(separator: "\n")
        return query + "&X-Amz-Signature=" + signature(request: request, credentials: credentials, region: region, timestamp: time, scope: scope)
    }

    package static func hex<D: Digest>(_ digest: D) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}

/// One bucket on AWS S3 or an S3-compatible service, spoken to directly (HTTPS, SigV4). Keys are paths without a
/// leading "/"; a folder is a key prefix ending in "/".
package nonisolated final class S3Client: Sendable {
    package let host: String
    package let port: Int?
    package let bucket: String
    package let region: String
    package let pathStyle: Bool
    private let credentials: S3Credentials
    private let transport: Transport
    var isOpen: Bool { transport.isOpen }
    func close() { transport.close() }

    /// Pages of a listing at most (a thousand keys each).
    package static let maxPages = 20_000
    /// An answer other than a download is read up to this much.
    package static let maxBody = 32 << 20

    /// Plain http only reaches a server on this Mac (a local MinIO); anywhere else, credentials go over https.
    /// `configuration`: tests answer requests themselves.
    package init(host: String, port: Int? = nil, bucket: String, region: String, pathStyle: Bool, credentials: S3Credentials,
         configuration: URLSessionConfiguration = .ephemeral) {
        self.host = host
        self.port = port
        self.bucket = bucket
        self.region = region
        // A bucket name with dots doesn't fit the endpoint's certificate as a subdomain.
        self.pathStyle = pathStyle || bucket.contains(".") || host.contains(":")
        self.credentials = credentials
        transport = Transport(configuration: configuration)
    }

    convenience init(server: RemoteServer, secret: String) throws {
        guard server.validate() == nil, let bucket = server.bucket, let region = server.region, let keyID = server.accessKeyID
        else { throw RemoteError.unknownServer }
        self.init(host: server.host, port: server.port, bucket: bucket, region: region, pathStyle: server.pathStyle ?? false,
                  credentials: S3Credentials(accessKeyID: keyID, secretAccessKey: secret))
    }

    private init(account: S3Client, bucket: String, region: String) {
        let endpoint = "s3." + account.region + ".amazonaws.com"
        let regionalAWS = account.host == endpoint || account.host == "s3.amazonaws.com"
        host = regionalAWS ? "s3." + region + ".amazonaws.com" : account.host
        self.region = regionalAWS ? region : account.region
        port = account.port
        self.bucket = bucket
        pathStyle = account.pathStyle || bucket.contains(".")
        credentials = account.credentials
        transport = account.transport
    }

    package func scoped(to bucket: String, region: String?) throws -> S3Client {
        guard self.bucket.isEmpty, RemoteServer.isValidBucket(bucket), region.map(RemoteServer.isValidRegion) != false
        else { throw S3Error.badResponse }
        return S3Client(account: self, bucket: bucket, region: region ?? self.region)
    }

    private final class Transport: Sendable {
        private let session: URLSession
        private let requests = Mutex<[UUID: @Sendable () -> Void]?>([:])

        var isOpen: Bool { requests.withLock { $0 != nil } }

        init(configuration: URLSessionConfiguration) {
            configuration.timeoutIntervalForRequest = 60
            configuration.httpCookieAcceptPolicy = .never
            configuration.urlCache = nil
            session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
        }
        func perform<Value: Sendable>(_ operation: @escaping @Sendable (URLSession) async throws -> Value) async throws -> Value {
            try Task.checkCancellation()
            let id = UUID()
            let task = try requests.withLock { pending in
                guard pending != nil else { throw CancellationError() }
                let task = Task { [session] in
                    try Task.checkCancellation()
                    return try await operation(session)
                }
                pending?[id] = { task.cancel() }
                return task
            }
            defer { requests.withLock { $0?[id] = nil } }
            return try await withTaskCancellationHandler {
                let value = try await task.value
                try Task.checkCancellation()
                guard isOpen else { throw CancellationError() }
                return value
            } onCancel: { task.cancel() }
        }

        func close() {
            let pending = requests.withLock { current in
                let pending = current
                current = nil
                return pending
            }
            pending?.values.forEach { $0() }
        }

        deinit { session.invalidateAndCancel() }
    }

    private var isLocal: Bool { ["localhost", "127.0.0.1", "::1"].contains(host.lowercased()) }

    // MARK: - Requests

    private func address(_ key: String) -> (String, String, String) {
        let scheme = isLocal ? "http" : "https"
        let serviceRoot = bucket.isEmpty
        let endpoint = host.contains(":") ? "[\(host)]" : host
        let authority = (pathStyle || serviceRoot ? endpoint : "\(bucket).\(endpoint)") + (port.map { ":\($0)" } ?? "")
        let path = (pathStyle && !serviceRoot ? "/\(bucket)/" : "/") + S3Signer.encode(key, keepSlash: true)
        return (scheme, authority, path)
    }

    func downloadLink(for key: String, expires: Int, date: Date = Date()) throws -> URL {
        guard isOpen else { throw CancellationError() }
        guard !bucket.isEmpty, !key.isEmpty else { throw S3Error.badResponse }
        let (scheme, authority, path) = address(key)
        let query = try S3Signer.downloadQuery(host: authority, path: path, credentials: credentials, region: region, date: date, expires: expires)
        guard let url = URL(string: "\(scheme)://\(authority)\(path)?\(query)") else { throw S3Error.badResponse }
        return url
    }

    private func request(_ method: String, key: String = "", query: [(String, String)] = [], headers: [String: String] = [:],
                         payloadHash: String = S3Signer.emptyHash) throws -> URLRequest {
        let (scheme, authority, path) = address(key)
        let encoded = query.map { "\(S3Signer.encode($0.0, keepSlash: false))=\(S3Signer.encode($0.1, keepSlash: false))" }.joined(separator: "&")
        let text = "\(scheme)://\(authority)\(path)" + (encoded.isEmpty ? "" : "?" + encoded)
        guard let url = URL(string: text), url.scheme == "https" || isLocal else { throw S3Error.insecure }
        var request = URLRequest(url: url)
        request.httpMethod = method
        let signature = S3Signer.sign(method: method, host: authority, path: path, query: query, headers: headers,
                                      payloadHash: payloadHash, credentials: credentials, region: region, date: Date())
        for (name, value) in headers.merging(signature, uniquingKeysWith: { _, new in new }) {
            request.setValue(value, forHTTPHeaderField: name)
        }
        return request
    }

    /// Throws the service's error for a failed response.
    private static func check(_ response: URLResponse, _ body: Data) throws {
        guard let http = response as? HTTPURLResponse else { throw S3Error.badResponse }
        guard (200..<300).contains(http.statusCode) else {
            let parsed = S3ErrorParser.parse(body)
            throw S3Error.service(status: http.statusCode, code: parsed.code.isEmpty ? "HTTP\(http.statusCode)" : parsed.code, message: parsed.message)
        }
    }

    /// A request's answer, read up to `maxBody` (a service that won't stop talking is cut off, not held in memory).
    @concurrent private func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        try await transport.perform { session in
            let (bytes, response) = try await session.bytes(for: request)
            if response.expectedContentLength > Int64(Self.maxBody) { throw S3Error.tooLarge }
            var body = Data()
            for try await byte in bytes {
                body.append(byte)
                if body.count > Self.maxBody { throw S3Error.tooLarge }
            }
            return (body, response)
        }
    }

    func checkedRequest(_ method: String, key: String, query: [(String, String)] = [],
                        headers: [String: String] = [:]) async throws -> (Data, HTTPURLResponse) {
        let (body, response) = try await send(request(method, key: key, query: query, headers: headers))
        try Self.check(response, body)
        guard let http = response as? HTTPURLResponse else { throw S3Error.badResponse }
        return (body, http)
    }

    // MARK: - Operations

    /// The account's general-purpose buckets. Service pages use ContinuationToken, distinct from ListObjectsV2.
    @concurrent func listBuckets() async throws -> [S3Bucket] {
        guard bucket.isEmpty else { throw S3Error.badResponse }
        var buckets: [S3Bucket] = []
        var tokens: Set<String> = [], names: Set<String> = []
        var next: String?
        repeat {
            try Task.checkCancellation()
            var query = [("max-buckets", "1000")]
            if let next { query.append(("continuation-token", next)) }
            let (body, response) = try await send(request("GET", query: query))
            try Self.check(response, body)
            let page = try S3BucketPage.parse(body)
            for item in page.buckets {
                guard names.insert(item.name).inserted, names.count <= 1_000_000 else { throw S3Error.badResponse }
                buckets.append(item)
            }
            next = page.token
            if let next, (!tokens.insert(next).inserted || tokens.count >= Self.maxPages) { throw S3Error.badResponse }
        } while next != nil
        return buckets
    }

    /// What's directly inside `prefix` ("" for the top, else ending in "/"): its folders and objects.
    @concurrent package func list(_ prefix: String) async throws -> [S3Item] {
        // The folder's own marker object ("photos/" inside "photos/") isn't an item of it.
        try await pages(prefix, delimiter: true).filter { $0.key != prefix }
    }

    /// Every object under `prefix`, at any depth (to copy, rename or delete a folder).
    @concurrent package func listAll(_ prefix: String) async throws -> [S3Item] {
        try await pages(prefix, delimiter: false)
    }

    /// A listing, page after page. A service repeating a continuation token, or saying there's more while sending
    /// nothing, is stopped rather than followed forever; so is one past a million keys.
    @concurrent private func pages(_ prefix: String, delimiter: Bool) async throws -> [S3Item] {
        var items: [S3Item] = []
        var token: String?
        var seen: Set<String> = []
        var count = 0
        repeat {
            try Task.checkCancellation()
            var query = [("list-type", "2"), ("prefix", prefix)]
            if delimiter { query.append(("delimiter", "/")) }
            if let token { query.append(("continuation-token", token)) }
            let (body, response) = try await send(request("GET", query: query))
            try Self.check(response, body)
            let page = S3ListParser.parse(body)
            guard page.valid else { throw S3Error.badResponse }
            items += page.items
            count += 1
            token = page.truncated ? page.nextToken : nil
            if let next = token, page.items.isEmpty || !seen.insert(next).inserted || next.isEmpty { throw S3Error.badResponse }
            if items.count > 1_000_000 || count > Self.maxPages { throw S3Error.badResponse }
        } while token != nil
        return items
    }

    @concurrent package func head(_ key: String) async throws -> S3Item? {
        let (body, response) = try await send(request("HEAD", key: key))
        if (response as? HTTPURLResponse)?.statusCode == 404 { return nil }
        try Self.check(response, body)
        guard let http = response as? HTTPURLResponse else { throw S3Error.badResponse }
        let size = Int64(http.value(forHTTPHeaderField: "Content-Length") ?? "") ?? 0
        let modified = http.value(forHTTPHeaderField: "Last-Modified").flatMap(Self.httpDate)
        return S3Item(key: key, size: size, modified: modified, isFolder: false)
    }

    /// The object at `key` into `destination` (replaced): at most `limit` bytes (the size it was listed with); `stop`
    /// ends it between chunks, as does cancelling the task.
    @concurrent package func download(_ key: String, to destination: URL, limit: Int64 = .max, progress: @escaping @Sendable (Int64) -> Void = { _ in },
                  stop: StopFlag = StopFlag()) async throws {
        let request = try request("GET", key: key)
        try await transport.perform { session in
            let (bytes, response) = try await session.bytes(for: request)
            try await Self.writeDownload(bytes, response: response, to: destination, limit: limit, progress: progress, stop: stop)
        }
    }

    private static func writeDownload(_ bytes: URLSession.AsyncBytes, response: URLResponse, to destination: URL,
                                      limit: Int64, progress: @Sendable (Int64) -> Void, stop: StopFlag) async throws {
        guard let http = response as? HTTPURLResponse else { throw S3Error.badResponse }
        guard (200..<300).contains(http.statusCode) else {
            var body = Data()
            for try await byte in bytes.prefix(64 * 1024) { body.append(byte) }
            try Self.check(response, body)
            return
        }
        if http.expectedContentLength > limit { throw S3Error.changed }
        guard FileManager.default.createFile(atPath: destination.path, contents: nil),
              let file = try? FileHandle(forWritingTo: destination) else { throw CocoaError(.fileWriteUnknown) }
        defer { try? file.close() }
        var buffer = Data()
        buffer.reserveCapacity(256 * 1024)
        var total: Int64 = 0
        for try await byte in bytes {
            buffer.append(byte)
            let (currentTotal, overflow) = total.addingReportingOverflow(Int64(buffer.count))
            if overflow || currentTotal > limit { throw S3Error.changed }
            if buffer.count >= 256 * 1024 {
                try Task.checkCancellation()
                if stop.isSet { throw CancellationError() }
                try file.write(contentsOf: buffer)
                total += Int64(buffer.count)
                buffer.removeAll(keepingCapacity: true)
                progress(total)
            }
        }
        try Task.checkCancellation()
        guard !stop.isSet else { throw CancellationError() }
        try file.write(contentsOf: buffer)
        progress(total + Int64(buffer.count))
    }

    /// The local file at `source` to `key` (replacing what's there). Up to 5 GB. `progress` gets the bytes sent.
    @concurrent package func upload(_ source: URL, to key: String, journal: UploadJournal? = nil, stop: StopFlag = StopFlag(),
                                    progress: @escaping @Sendable (Int64) -> Void = { _ in }) async throws {
        let file = try UploadSource(source)
        if let expected = journal?.expectedSource, expected != file.fingerprint { throw S3Error.changed }
        let size = file.fingerprint.size
        if journal != nil || size >= Self.multipartThreshold {
            let lease = try lease(for: source, key: key, journal: journal)
            return try await uploadMultipart(file, key: key, lease: lease, mayReplace: journal?.mayReplace ?? true, stop: stop, progress: progress)
        }
        let data = size == 0 ? Data() : try file.read(offset: 0, length: Int(size))
        try file.verify()
        var request = try request("PUT", key: key, headers: ["Content-Length": String(size)], payloadHash: S3Signer.unsignedPayload)
        request.timeoutInterval = 3600
        let (body, response) = try await transport.perform { [request] session in
            let task = session.uploadTask(with: request, from: data)
            return try await S3Upload.response(to: task, maximumBytes: Self.maxBody, progress: progress)
        }
        try Self.check(response, body)
    }

    func lease(for source: URL, key: String, journal: UploadJournal?) throws -> UploadJournal.Lease? {
        try journal?.lease(for: [host, String(port ?? 0), bucket, region, credentials.accessKeyID, key, source.path])
    }

    func discardUpload(_ source: URL, key: String, journal: UploadJournal) async throws {
        guard let lease = try lease(for: source, key: key, journal: journal), let receipt = try lease.read() else { return }
        if !receipt.completed { try await abortUpload(key: key, id: receipt.uploadID) }
        try lease.clear()
    }

    func uploadBytes(_ bytes: Data, method: String, key: String, query: [(String, String)], headers: [String: String] = [:],
                     progress: @escaping @Sendable (Int64) -> Void = { _ in }) async throws -> (Data, HTTPURLResponse) {
        let hash = S3Signer.hex(SHA256.hash(data: bytes))
        let request = try request(method, key: key, query: query, headers: headers, payloadHash: hash)
        let (body, response) = try await transport.perform { session in
            try await S3Upload.response(to: session.uploadTask(with: request, from: bytes), maximumBytes: Self.maxBody, progress: progress)
        }
        try Self.check(response, body)
        guard let http = response as? HTTPURLResponse else { throw S3Error.badResponse }
        return (body, http)
    }

    /// An empty "folder/" marker, so a new folder shows before anything is in it.
    @concurrent package func makeFolder(_ prefix: String) async throws {
        let request = try request("PUT", key: prefix, headers: ["Content-Length": "0"])
        let (body, response) = try await transport.perform { session in
            let task = session.uploadTask(with: request, from: Data())
            return try await S3Upload.response(to: task, maximumBytes: Self.maxBody, progress: { _ in })
        }
        try Self.check(response, body)
    }

    /// A server-side copy (no download), up to 5 GB.
    @concurrent package func copy(_ key: String, to newKey: String) async throws {
        let source = "/" + bucket + "/" + S3Signer.encode(key, keepSlash: true)
        let (body, response) = try await send(request("PUT", key: newKey, headers: ["x-amz-copy-source": source]))
        try Self.check(response, body)
        // A copy can fail after the 200 has started (the error is in the body): it only counts with its result.
        guard body.range(of: Data("<CopyObjectResult".utf8)) != nil, S3ErrorParser.parse(body).code.isEmpty else { throw S3Error.badResponse }
    }

    @concurrent package func delete(_ key: String) async throws {
        guard !key.isEmpty else { throw S3Error.badResponse }
        let (body, response) = try await send(request("DELETE", key: key))
        try Self.check(response, body)
    }

    private static func httpDate(_ text: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: text)
    }
}

/// Requests are signed for one host: a redirect would send them (and their credentials) somewhere else, so none is
/// followed; the service's answer stands (an error, say, for the wrong region).
nonisolated private final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

// MARK: - XML

/// S3 never sends a DTD: one that does could expand entities without end, so it isn't parsed at all. Nor anything but
/// UTF-8 (a NUL byte means UTF-16 or worse, where the check above wouldn't see the declaration).
nonisolated func declaresDocumentType(_ data: Data) -> Bool {
    data.range(of: Data("<!DOCTYPE".utf8)) != nil || data.range(of: Data("<!ENTITY".utf8)) != nil || data.contains(0)
}

/// ListObjectsV2's answer. Foundation's parser doesn't fetch external entities, and the answer is size-checked first.
package nonisolated final class S3ListParser: NSObject, XMLParserDelegate {
    package var items: [S3Item] = []
    package var truncated = false
    package var nextToken: String?
    package var valid = false
    private var path: [String] = []
    private var text = ""
    private var key = "", size: Int64 = 0, modified: Date?

    package static func parse(_ data: Data, makeParser: (Data) -> XMLParser = XMLParser.init(data:)) -> S3ListParser {
        let delegate = S3ListParser()
        guard data.count <= 64 << 20, !declaresDocumentType(data) else { return delegate }
        let parser = makeParser(data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        delegate.valid = (try? STXMLReader.parse(parser)) != nil && delegate.sawRoot
        return delegate
    }

    private var sawRoot = false
    private let iso: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private let isoWhole = ISO8601DateFormatter()

    package func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
        path.append(name)
        text = ""
        if name == "ListBucketResult" { sawRoot = true }
        if name == "Contents" || name == "CommonPrefixes" { key = ""; size = 0; modified = nil }
    }

    package func parser(_ parser: XMLParser, foundCharacters string: String) {
        if text.count < 4096 { text += string }
    }

    package func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        let parent = path.count >= 2 ? path[path.count - 2] : ""
        switch (parent, name) {
        case ("Contents", "Key"), ("CommonPrefixes", "Prefix"): key = text
        // Never negative or absurd, whatever the service says (sums of sizes mustn't overflow).
        case ("Contents", "Size"): size = min(max(Int64(text) ?? 0, 0), 1 << 44)
        case ("Contents", "LastModified"): modified = iso.date(from: text) ?? isoWhole.date(from: text)
        case ("ListBucketResult", "IsTruncated"): truncated = text == "true"
        case ("ListBucketResult", "NextContinuationToken"): nextToken = text
        case (_, "Contents"): if !key.isEmpty { items.append(S3Item(key: key, size: size, modified: modified, isFolder: false)) }
        case (_, "CommonPrefixes"): if !key.isEmpty { items.append(S3Item(key: key, size: 0, modified: nil, isFolder: true)) }
        default: break
        }
        if !path.isEmpty { path.removeLast() }
        text = ""
    }
}

/// `<Error><Code>…</Code><Message>…</Message></Error>`.
package nonisolated final class S3ErrorParser: NSObject, XMLParserDelegate {
    package var code = ""
    package var message = ""
    private var current = ""
    private var text = ""

    package static func parse(_ data: Data, makeParser: (Data) -> XMLParser = XMLParser.init(data:)) -> S3ErrorParser {
        let delegate = S3ErrorParser()
        guard !data.isEmpty, data.count <= 1 << 20, !declaresDocumentType(data) else { return delegate }
        let parser = makeParser(data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        guard (try? STXMLReader.parse(parser)) != nil else { return S3ErrorParser() }
        return delegate
    }

    package func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
        current = name
        text = ""
    }

    package func parser(_ parser: XMLParser, foundCharacters string: String) {
        if text.count < 1000 { text += string }
    }

    package func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        if name == "Code" { code = text }
        if name == "Message" { message = text }
    }
}
