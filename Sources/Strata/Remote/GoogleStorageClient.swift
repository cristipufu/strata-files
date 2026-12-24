import Foundation

nonisolated final class GoogleStorageClient: StagedObjectWriter {
    private struct ObjectInfo: Decodable {
        let name: String
        let size: String
        let generation: String
        let updated: String?
        let timeDeleted: String?
        let etag: String?
        let contentType: String?
        let cacheControl: String?
        let contentEncoding: String?
        let contentDisposition: String?
        let storageClass: String?
        let metadata: [String: String]?
    }
    private struct Page: Decodable {
        let items: [ObjectInfo]?
        let prefixes: [String]?
        let nextPageToken: String?
    }
    private struct Rewrite: Decodable {
        let done: Bool
        let rewriteToken: String?
        let resource: ObjectInfo?
    }

    private let bucket: String
    private let service: GoogleStorageService
    var isOpen: Bool { service.isOpen }
    func close() { service.close() }
    var uploadScope: [String] { ["gcs", service.auth.identity.project, service.auth.identity.email, bucket] }

    init(service: GoogleStorageService, bucket: String) throws {
        guard GoogleStorageCredentials.validBucket(bucket) else { throw RemoteServer.Problem.bucket }
        self.bucket = bucket
        self.service = service
    }

    func downloadLink(for key: String, expires: Int, date: Date) throws -> URL {
        guard isOpen else { throw CancellationError() }
        return try service.auth.downloadLink(bucket: bucket, key: key, expires: expires, date: date)
    }

    private var collection: String { "/storage/v1/b/" + bucket + "/o" }
    private func objectPath(_ key: String) -> String { collection + "/" + S3Signer.encode(key, keepSlash: false) }

    private func info(_ key: String) async throws -> ObjectInfo {
        let (body, _) = try await service.call("GET", path: objectPath(key))
        let object = try JSONDecoder().decode(ObjectInfo.self, from: body)
        guard object.name.utf8.elementsEqual(key.utf8) else { throw S3Error.badResponse }
        return object
    }

    private func location(_ key: String) -> ObjectLocation { ObjectLocation(host: "storage.googleapis.com", port: nil, bucket: bucket, key: key) }

    func metadata(for key: String) async throws -> ObjectMetadata {
        let object = try await info(key)
        var headers = Dictionary(uniqueKeysWithValues: (object.metadata ?? [:]).map { ("x-goog-meta-" + $0.key, $0.value) })
        headers["content-type"] = object.contentType
        headers["cache-control"] = object.cacheControl
        headers["content-length"] = object.size
        headers["content-encoding"] = object.contentEncoding
        headers["content-disposition"] = object.contentDisposition
        headers["x-goog-storage-class"] = object.storageClass
        headers["x-goog-generation"] = object.generation
        headers["etag"] = object.etag
        return ObjectMetadata(object: location(key), headers: headers, etag: object.etag, version: object.generation)
    }

    func currentVersion(for key: String) async throws -> String? {
        do { return try await info(key).generation }
        catch S3Error.service(status: 404, code: _, message: _) { return nil }
    }

    private func listing(_ prefix: String, scope: ObjectListing) async throws -> ([ObjectInfo], [String]) {
        var query = [("prefix",prefix)]
        if scope == .children { query.append(("delimiter","/")) }
        if scope == .versions { query.append(("versions","true")) }
        var objects: [ObjectInfo] = [], directories: [String] = [], next: String?, seen = Set<String>()
        repeat {
            let parameters = query + (next.map { [("pageToken",$0)] } ?? [])
            let (body, _) = try await service.call("GET", path: collection, query: parameters)
            let page = try JSONDecoder().decode(Page.self, from: body)
            objects += (page.items ?? []).filter { scope.includes($0.name, prefix: prefix) }
            if scope == .children { directories += (page.prefixes ?? []).filter { scope.includes($0, prefix: prefix) } }
            guard objects.count + directories.count <= 300_000 else { throw S3Error.tooLarge }
            next = page.nextPageToken
            if let next, next.isEmpty || !seen.insert(next).inserted || seen.count > S3Client.maxPages { throw S3Error.badResponse }
        } while next != nil
        return (objects, directories)
    }

    private func item(_ object: ObjectInfo) throws -> S3Item {
        guard let size = Int64(object.size), size >= 0 else { throw S3Error.badResponse }
        return S3Item(key: object.name, size: size, modified: object.updated.flatMap(Self.date), isFolder: false)
    }

    private static func date(_ string: String) -> Date? {
        let format = ISO8601DateFormatter()
        format.formatOptions = [.withInternetDateTime,.withFractionalSeconds]
        return format.date(from: string) ?? ISO8601DateFormatter().date(from: string)
    }

    func list(_ prefix: String) async throws -> [S3Item] {
        let (objects, folders) = try await listing(prefix, scope: .children)
        return try objects.map(item) + folders.map { S3Item(key: $0, size: 0, modified: nil, isFolder: true) }
    }
    func listAll(_ prefix: String) async throws -> [S3Item] { try await listing(prefix, scope: .descendants).0.map(item) }
    func head(_ key: String) async throws -> S3Item? {
        do { return try await item(info(key)) }
        catch S3Error.service(status: 404, code: _, message: _) { return nil }
    }

    func revisions(for key: String) async throws -> [ObjectRevision] {
        let current = try await currentVersion(for: key)
        return try await listing(key, scope: .versions).0.map { entry in
            guard let date = entry.updated.flatMap(Self.date), let size = Int64(entry.size), size >= 0 else { throw S3Error.badResponse }
            return ObjectRevision(object: location(key), id: entry.generation, modified: date, size: size, isLatest: entry.generation == current)
        }.sorted { $0.modified > $1.modified }
    }

    func restore(_ revision: ObjectRevision, key: String, expected: ObjectMetadata) async throws {
        guard revision.object == location(key), expected.object == revision.object, !revision.isLatest, let current = expected.version else { throw S3Error.changed }
        try await rewrite(key, generation: revision.id, to: key, expected: current)
    }

    func removeCopied(_ source: ObjectMetadata) async throws {
        guard source.object == location(source.object.key), let generation = source.version else { throw S3Error.changed }
        _ = try await service.call("DELETE", path: objectPath(source.object.key), query: [("ifGenerationMatch",generation)])
    }

    @discardableResult func copyForMove(_ key: String, to newKey: String) async throws -> ObjectMetadata {
        let source = try await metadata(for: key)
        guard let generation = source.version else { throw S3Error.badResponse }
        try await rewrite(key, generation: generation, to: newKey, expected: "0")
        return source
    }

    private func rewrite(_ key: String, generation: String, to destination: String, expected: String) async throws {
        let path = objectPath(key) + "/rewriteTo/b/" + bucket + "/o/" + S3Signer.encode(destination, keepSlash: false)
        var next: String?, seen = Set<String>()
        repeat {
            let query = [("sourceGeneration",generation),("ifGenerationMatch",expected)] + (next.map { [("rewriteToken",$0)] } ?? [])
            let (body, _) = try await service.call("POST", path: path, query: query)
            let result = try JSONDecoder().decode(Rewrite.self, from: body)
            if result.done {
                guard result.resource?.name.utf8.elementsEqual(destination.utf8) == true else { throw S3Error.badResponse }
                return
            }
            guard let marker = result.rewriteToken, !marker.isEmpty, seen.insert(marker).inserted, seen.count <= 100_000 else { throw S3Error.badResponse }
            next = marker
        } while next != nil
    }

    func download(_ key: String, to destination: URL, limit: Int64, progress: @escaping @Sendable (Int64) -> Void, stop: StopFlag) async throws {
        let request = try await service.request("GET", path: objectPath(key), query: [("alt","media")])
        try await service.http.perform { session in
            let (bytes, reply) = try await session.bytes(for: request)
            try await S3Client.writeDownload(bytes, response: reply, to: destination, limit: limit, progress: progress, stop: stop)
        }
    }

    func stream(_ key: String, limit: Int64, stop: StopFlag, consume: @escaping @Sendable (Data) async throws -> Void) async throws {
        let request = try await service.request("GET", path: objectPath(key), query: [("alt","media")])
        try await service.http.perform { session in
            let (bytes, reply) = try await session.bytes(for: request)
            try await S3Client.consumeDownload(bytes, response: reply, limit: limit, progress: { _ in }, stop: stop, consume: consume)
        }
    }

    func delete(_ key: String) async throws { _ = try await service.call("DELETE", path: objectPath(key)) }
    func makeFolder(_ prefix: String) async throws { try await uploadMedia(Data(), key: prefix, extra: [("ifGenerationMatch","0")], progress: { _ in }) }

    func smallUpload(_ data: Data, key: String, condition: ObjectWriteCondition, progress: @escaping @Sendable (Int64) -> Void) async throws {
        try await uploadMedia(data, key: key, extra: condition.generation, progress: progress)
    }

    private func uploadMedia(_ data: Data, key: String, extra: [(String,String)], progress: @escaping @Sendable (Int64) -> Void) async throws {
        _ = try await service.call("POST", path: "/upload" + collection, query: [("uploadType","media"),("name",key)] + extra,
                           headers: ["Content-Type":"application/octet-stream"], data: data, progress: progress)
    }

    func begin(for key: String, size: Int64, publication: UUID, replacing version: String?) async throws -> String {
        let metadata = ["name":key, "metadata":["strata-upload-id":publication.uuidString]] as [String: Any]
        let (_, reply) = try await service.call("POST", path: "/upload" + collection, query: [("uploadType","resumable"),("ifGenerationMatch",version ?? "0")],
                                        headers: ["Content-Type":"application/json","X-Upload-Content-Length":String(size)],
                                        data: JSONSerialization.data(withJSONObject: metadata))
        guard let location = reply.value(forHTTPHeaderField: "Location") else { throw S3Error.badResponse }
        return try sessionURL(location).absoluteString
    }

    private func sessionURL(_ raw: String) throws -> URL {
        guard let parts = URLComponents(string: raw), parts.scheme == "https", parts.host == "storage.googleapis.com",
              parts.port == nil || parts.port == 443, parts.user == nil, parts.password == nil, parts.fragment == nil,
              parts.percentEncodedPath == "/upload" + collection, parts.queryItems?.contains(where: { $0.name == "upload_id" && $0.value?.isEmpty == false }) == true,
              let url = parts.url else { throw S3Error.badResponse }
        return url
    }

    private func session(_ method: String, receipt: UploadReceipt, range: String? = nil, data: Data? = nil,
                         progress: @escaping @Sendable (Int64) -> Void = { _ in }) async throws -> (Data,HTTPURLResponse) {
        var request = URLRequest(url: try sessionURL(receipt.uploadID))
        request.httpMethod = method
        request.setValue(range, forHTTPHeaderField: "Content-Range")
        request.setValue(String(data?.count ?? 0), forHTTPHeaderField: "Content-Length")
        return try await service.http.response(request, uploading: data, maximum: 1 << 20, progress: progress)
    }

    private func offset(_ reply: HTTPURLResponse, limit: Int64) throws -> Int64 {
        guard let range = reply.value(forHTTPHeaderField: "Range") else { return 0 }
        guard range.hasPrefix("bytes=0-"), let last = Int64(range.dropFirst(8)), last >= 0, last < limit else { throw S3Error.badResponse }
        return last + 1
    }

    func accepted(for key: String, receipt: UploadReceipt) async throws -> Int64 {
        let size = receipt.size
        let (_, reply) = try await session("PUT", receipt: receipt, range: "bytes */\(size)", data: Data())
        if reply.statusCode == 308 { return try offset(reply, limit: size) }
        if [404, 410].contains(reply.statusCode) || (200..<300).contains(reply.statusCode) {
            try await publish(key: key, receipt: receipt)
            return size
        }
        try service.requireSuccess(reply)
        throw S3Error.badResponse
    }

    func stage(_ data: Data, offset base: Int64, key: String, receipt: UploadReceipt, progress: @escaping @Sendable (Int64) -> Void) async throws {
        let end = base + Int64(data.count)
        let range = receipt.size == 0 ? "bytes */0" : "bytes \(base)-\(end - 1)/\(receipt.size)"
        let (_, response) = try await session("PUT", receipt: receipt, range: range, data: data, progress: progress)
        if response.statusCode == 308 {
            guard try offset(response, limit: receipt.size) == end else { throw S3Error.changed }
        } else {
            try service.requireSuccess(response)
            guard end == receipt.size else { throw S3Error.badResponse }
        }
    }

    func publish(key: String, receipt: UploadReceipt) async throws {
        let object = try await info(key)
        guard object.metadata?["strata-upload-id"] == receipt.publicationID.uuidString, Int64(object.size) == receipt.size else { throw S3Error.changed }
    }

    func abandon(key: String, receipt: UploadReceipt) async throws {
        let (_, response) = try await session("DELETE", receipt: receipt)
        if [404, 410, 499].contains(response.statusCode) { return }
        try service.requireSuccess(response)
    }
}
