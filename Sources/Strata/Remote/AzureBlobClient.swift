import Foundation

nonisolated final class AzureBlobClient: StagedObjectWriter {
    private let auth: AzureBlobSigning
    private let container: String
    private let http: ObjectHTTP
    var isOpen: Bool { http.isOpen }
    func close() { http.close() }
    var uploadScope: [String] { ["azure", auth.credentials.endpoint.absoluteString, auth.credentials.account, container] }

    init(credentials: AzureBlobCredentials, container: String, configuration: URLSessionConfiguration = .ephemeral) throws {
        guard AzureBlobCredentials.validContainer(container) else { throw RemoteServer.Problem.bucket }
        auth = AzureBlobSigning(credentials: credentials)
        self.container = container
        http = ObjectHTTP(configuration: configuration)
    }

    private func address(_ key: String, query: [(String, String)] = []) throws -> URL {
        guard var parts = URLComponents(url: auth.credentials.endpoint, resolvingAgainstBaseURL: false) else { throw S3Error.badResponse }
        parts.percentEncodedPath = "/" + container + (key.isEmpty ? "" : "/" + S3Signer.encode(key, keepSlash: true))
        parts.percentEncodedQuery = query.isEmpty ? nil : S3Signer.canonicalQuery(query)
        guard let url = parts.url else { throw S3Error.badResponse }
        return url
    }

    func downloadLink(for key: String, expires: Int, date: Date) throws -> URL {
        guard isOpen else { throw CancellationError() }
        return try address(key, query: auth.downloadQuery(container: container, key: key, expires: expires, date: date))
    }

    private func request(_ method: String, _ key: String, query: [(String, String)] = [], headers: [String: String] = [:],
                         length: Int? = nil) throws -> URLRequest {
        var request = URLRequest(url: try address(key, query: query))
        request.httpMethod = method
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        if let length { request.setValue(String(length), forHTTPHeaderField: "Content-Length") }
        try auth.sign(&request)
        return request
    }

    @discardableResult
    private func call(_ method: String, _ key: String, query: [(String, String)] = [], headers: [String: String] = [:], data: Data? = nil,
                      progress: @escaping @Sendable (Int64) -> Void = { _ in }) async throws -> (Data, HTTPURLResponse) {
        let request = try request(method, key, query: query, headers: headers, length: data?.count)
        let (body, response) = try await http.response(request, uploading: data, progress: progress)
        guard (200..<300).contains(response.statusCode) else {
            let code = response.value(forHTTPHeaderField: "x-ms-error-code") ?? "HTTP\(response.statusCode)"
            throw S3Error.service(status: response.statusCode, code: code, message: "")
        }
        return (body, response)
    }

    private func location(_ key: String) -> ObjectLocation {
        ObjectLocation(host: auth.credentials.endpoint.host ?? "", port: auth.credentials.endpoint.port, bucket: container, key: key)
    }

    func metadata(for key: String) async throws -> ObjectMetadata {
        let (_, reply) = try await call("HEAD", key)
        return metadata(key: key, reply: reply)
    }

    private func metadata(key: String, reply: HTTPURLResponse) -> ObjectMetadata {
        var headers: [String: String] = [:]
        for (key, value) in reply.allHeaderFields {
            guard let name = (key as? String)?.lowercased(), let value = value as? String,
                  name.hasPrefix("content-") || name.hasPrefix("x-ms-meta-") || ["cache-control", "etag", "last-modified", "x-ms-version-id", "x-ms-access-tier"].contains(name) else { continue }
            headers[name] = value
        }
        return ObjectMetadata(object: location(key), headers: headers, etag: headers["etag"], version: headers["x-ms-version-id"])
    }

    func currentVersion(for key: String) async throws -> String? {
        do {
            guard let tag = try await metadata(for: key).etag else { throw S3Error.badResponse }
            return tag
        } catch S3Error.service(status: 404, code: _, message: _) { return nil }
    }

    func head(_ key: String) async throws -> S3Item? {
        do {
            let meta = try await metadata(for: key)
            guard let size = meta.headers["content-length"].flatMap(Int64.init), size >= 0 else { throw S3Error.badResponse }
            return S3Item(key: key, size: size, modified: nil, isFolder: false)
        } catch S3Error.service(status: 404, code: _, message: _) { return nil }
    }

    private func pages(_ prefix: String, folders: Bool, versions: Bool) async throws -> [AzureBlobPage.Blob] {
        var base = [("restype","container"), ("comp","list"), ("prefix",prefix)]
        if folders { base.append(("delimiter","/")) }
        if versions { base.append(("include","versions")) }
        var result: [AzureBlobPage.Blob] = [], seen = Set<String>(), marker: String?
        repeat {
            let query = base + (marker.map { [("marker", $0)] } ?? [])
            let (body, _) = try await call("GET", "", query: query)
            let page = try AzureBlobPage.parse(body)
            result += page.blobs.filter { versions ? $0.name == prefix : $0.name.hasPrefix(prefix) }
            guard result.count <= 300_000 else { throw S3Error.tooLarge }
            marker = page.next
            if let marker, !seen.insert(marker).inserted || seen.count > S3Client.maxPages { throw S3Error.badResponse }
        } while marker != nil
        return result
    }

    func list(_ prefix: String) async throws -> [S3Item] { try await items(prefix, folders: true) }
    func listAll(_ prefix: String) async throws -> [S3Item] { try await items(prefix, folders: false) }

    private func items(_ prefix: String, folders: Bool) async throws -> [S3Item] {
        try await pages(prefix, folders: folders, versions: false).map { S3Item(key: $0.name, size: $0.size, modified: $0.modified, isFolder: $0.prefix) }
    }

    func revisions(for key: String) async throws -> [ObjectRevision] {
        try await pages(key, folders: false, versions: true).compactMap {
            guard let version = $0.version, !$0.prefix, let date = $0.modified else { return nil }
            return ObjectRevision(object: location(key), id: version, modified: date, size: $0.size, isLatest: $0.latest)
        }.sorted { $0.modified > $1.modified }
    }

    func download(_ key: String, to destination: URL, limit: Int64, progress: @escaping @Sendable (Int64) -> Void, stop: StopFlag) async throws {
        let request = try request("GET", key)
        try await http.perform { session in
            let (bytes, response) = try await session.bytes(for: request)
            try await S3Client.writeDownload(bytes, response: response, to: destination, limit: limit, progress: progress, stop: stop)
        }
    }

    func stream(_ key: String, limit: Int64, stop: StopFlag, consume: @escaping @Sendable (Data) async throws -> Void) async throws {
        let request = try request("GET", key)
        try await http.perform { session in
            let (bytes, response) = try await session.bytes(for: request)
            try await S3Client.consumeDownload(bytes, response: response, limit: limit, progress: { _ in }, stop: stop, consume: consume)
        }
    }

    func smallUpload(_ data: Data, key: String, condition: ObjectWriteCondition, progress: @escaping @Sendable (Int64) -> Void) async throws {
        try await call("PUT", key, headers: condition.headers.merging(["x-ms-blob-type": "BlockBlob", "Content-Type": "application/octet-stream"]) { old, _ in old }, data: data, progress: progress)
    }

    func makeFolder(_ prefix: String) async throws {
        try await call("PUT", prefix, headers: ["x-ms-blob-type": "BlockBlob", "If-None-Match": "*"], data: Data())
    }

    func delete(_ key: String) async throws { try await call("DELETE", key) }

    func begin(for key: String, size: Int64, publication: UUID, replacing version: String?) async throws -> String {
        guard size <= Int64(50_000) * (8 << 20) else { throw S3Error.tooLarge }
        return publication.uuidString
    }

    private func block(_ id: String, number: Int) -> String {
        Data((id + "-" + String(format: "%08d", number)).utf8).base64EncodedString()
    }

    func stage(_ data: Data, offset: Int64, key: String, receipt: UploadReceipt, progress: @escaping @Sendable (Int64) -> Void) async throws {
        let id = block(receipt.uploadID, number: Int(offset / Int64(receipt.partSize)))
        try await call("PUT", key, query: [("comp","block"), ("blockid",id)], data: data, progress: progress)
    }

    func accepted(for key: String, receipt: UploadReceipt) async throws -> Int64 {
        // A crash after Put Block List may leave only the publication marker, and no uncommitted blocks.
        if try await published(key, receipt) { return receipt.size }
        let body: Data
        do { (body, _) = try await call("GET", key, query: [("comp","blocklist"), ("blocklisttype","uncommitted")]) }
        catch S3Error.service(status: 404, code: _, message: _) { return 0 }
        let list = try S3Records.parse(body, root: "BlockList", records: ["Block"], inside: ["UncommittedBlocks"], maximumRecords: 100_000)
        var blocks: [String: Int64] = [:]
        for (_, fields) in list.records {
            guard let name = fields["Name"], let size = fields["Size"].flatMap(Int64.init), size >= 0,
                  blocks.updateValue(size, forKey: name) == nil else { throw S3Error.badResponse }
        }
        let size = receipt.size
        var position: Int64 = 0
        while position < size {
            let length = min(Int64(receipt.partSize), size - position)
            guard blocks[block(receipt.uploadID, number: Int(position / Int64(receipt.partSize)))] == length else { break }
            position += length
        }
        return position
    }

    private func published(_ key: String, _ receipt: UploadReceipt) async throws -> Bool {
        do {
            let meta = try await metadata(for: key)
            return meta.headers["x-ms-meta-stratauploadid"] == receipt.publicationID.uuidString &&
                meta.headers["content-length"] == String(receipt.size)
        } catch S3Error.service(status: 404, code: _, message: _) { return false }
    }

    func publish(key: String, receipt: UploadReceipt) async throws {
        if try await published(key, receipt) { return }
        let count = Int((receipt.size + Int64(receipt.partSize) - 1) / Int64(receipt.partSize))
        let condition = receipt.destinationETag.map { ["If-Match": $0] } ?? ["If-None-Match": "*"]
        try await commit(key, upload: receipt.uploadID, count: count, headers: condition.merging(["x-ms-meta-stratauploadid": receipt.publicationID.uuidString]) { old, _ in old })
    }

    private func commit(_ key: String, upload: String, count: Int, headers: [String: String]) async throws {
        guard (0...50_000).contains(count) else { throw S3Error.tooLarge }
        let blocks = (0..<count).map { "<Uncommitted>" + block(upload, number: $0) + "</Uncommitted>" }.joined()
        try await call("PUT", key, query: [("comp","blocklist")], headers: headers, data: Data(("<BlockList>" + blocks + "</BlockList>").utf8))
    }

    /// Azure expires uncommitted blocks. Deleting the blob would also delete the user's previously published object.
    func abandon(key: String, receipt: UploadReceipt) async throws { }

    func removeCopied(_ source: ObjectMetadata) async throws {
        guard source.object == location(source.object.key), let etag = source.etag else { throw S3Error.changed }
        try await call("DELETE", source.object.key, headers: ["If-Match": etag])
    }

    @discardableResult func copyForMove(_ key: String, to newKey: String) async throws -> ObjectMetadata {
        let source = try await metadata(for: key)
        try await copy(key, version: nil, metadata: source, to: newKey, condition: ["If-None-Match": "*"])
        return source
    }

    func restore(_ revision: ObjectRevision, key: String, expected: ObjectMetadata) async throws {
        guard revision.object == location(key), expected.object == revision.object, !revision.isLatest, let tag = expected.etag else { throw S3Error.changed }
        let current = try await metadata(for: key)
        guard current.etag == tag, current.version == expected.version else { throw S3Error.changed }
        let (_, response) = try await call("HEAD", key, query: [("versionid", revision.id)])
        let meta = metadata(key: key, reply: response)
        guard meta.version == revision.id else { throw S3Error.changed }
        try await copy(key, version: revision.id, metadata: meta, to: key, condition: ["If-Match": tag])
    }

    private func copy(_ key: String, version: String?, metadata: ObjectMetadata, to destination: String, condition: [String: String]) async throws {
        guard let size = metadata.headers["content-length"].flatMap(Int64.init), size >= 0, let etag = metadata.etag else { throw S3Error.badResponse }
        let signed = try address(key, query: auth.downloadQuery(container: container, key: key, expires: 3600, date: Date(), versionID: version))
        let sourceHeaders = ["x-ms-copy-source": signed.absoluteString, "x-ms-source-if-match": etag]
        if size <= 256 << 20 {
            try await call("PUT", destination, headers: condition.merging(sourceHeaders) { old, _ in old }.merging(["x-ms-blob-type": "BlockBlob", "x-ms-copy-source-blob-properties": "true"]) { old, _ in old }, data: Data())
            return
        }
        let chunk: Int64 = 64 << 20
        let count = (size - 1) / chunk + 1
        guard count <= 50_000 else { throw S3Error.tooLarge }
        let upload = UUID().uuidString
        for part in 0..<Int(count) {
            let start = Int64(part) * chunk
            let range = "bytes=\(start)-\(min(size, start + chunk) - 1)"
            try await call("PUT", destination, query: [("comp","block"), ("blockid",block(upload, number: part))],
                           headers: sourceHeaders.merging(["x-ms-source-range": range]) { old, _ in old }, data: Data())
        }
        var headers = condition
        for name in ["content-type", "cache-control", "content-encoding", "content-disposition", "content-language"] {
            headers["x-ms-blob-" + name] = metadata.headers[name]
        }
        for (name, value) in metadata.headers where name.hasPrefix("x-ms-meta-") { headers[name] = value }
        try await commit(destination, upload: upload, count: Int(count), headers: headers)
    }
}
