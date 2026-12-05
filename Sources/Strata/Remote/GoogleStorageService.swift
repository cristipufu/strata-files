import Foundation

/// A project browser and its buckets share both the HTTP session and the service account's token.
nonisolated final class GoogleStorageService: ObjectAccountClient {
    private struct BucketList: Decodable {
        private enum Fields: String, CodingKey { case kind, items, nextPageToken, name }
        let page: ObjectBucketPage

        init(from decoder: any Decoder) throws {
            let fields = try decoder.container(keyedBy: Fields.self)
            guard try fields.decode(String.self, forKey: .kind) == "storage#buckets" else { throw S3Error.badResponse }
            var buckets: [ObjectBucket] = []
            if fields.contains(.items) {
                var items = try fields.nestedUnkeyedContainer(forKey: .items)
                while !items.isAtEnd {
                    guard buckets.count < ObjectBucketPage.limit else { throw S3Error.badResponse }
                    let item = try items.nestedContainer(keyedBy: Fields.self)
                    buckets.append(ObjectBucket(name: try item.decode(String.self, forKey: .name)))
                }
            }
            page = ObjectBucketPage(buckets: buckets, next: try fields.decodeIfPresent(String.self, forKey: .nextPageToken))
        }
    }

    let provider = RemoteServer.Kind.googleStorage
    let auth: GoogleStorageAuth
    let http: ObjectHTTP
    private let token: GoogleStorageToken

    init(credentials: GoogleStorageCredentials, configuration: URLSessionConfiguration = .ephemeral) throws {
        auth = try GoogleStorageAuth(credentials)
        http = ObjectHTTP(configuration: configuration)
        token = GoogleStorageToken(auth: auth, http: http)
    }

    var isOpen: Bool { http.isOpen }
    func close() { http.close() }

    func openBucket(_ bucket: ObjectBucket) throws -> any ObjectBucketClient {
        try GoogleStorageClient(service: self, bucket: bucket.name)
    }

    func bucketPage(prefix: String, after token: String?) async throws -> ObjectBucketPage {
        var query = [("project", auth.identity.project), ("maxResults", String(ObjectBucketPage.limit)), ("fields", "kind,items(name),nextPageToken")]
        if !prefix.isEmpty { query.append(("prefix", prefix)) }
        if let token { query.append(("pageToken", token)) }
        let request = try await request("GET", path: "/storage/v1/b", query: query)
        // The projection contains only names (at most 222 bytes each) and a continuation token.
        let (data, reply) = try await http.response(request, maximum: 1 << 20)
        try requireSuccess(reply)
        return try JSONDecoder().decode(BucketList.self, from: data).page
    }

    func request(_ method: String, path: String, query: [(String,String)] = [], headers: [String:String] = [:]) async throws -> URLRequest {
        let suffix = query.isEmpty ? "" : "?" + S3Signer.canonicalQuery(query)
        guard let url = URL(string: "https://storage.googleapis.com" + path + suffix) else { throw S3Error.badResponse }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer " + (try await token.get()), forHTTPHeaderField: "Authorization")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        return request
    }

    func requireSuccess(_ reply: HTTPURLResponse) throws {
        guard (200..<300).contains(reply.statusCode) else { throw S3Error.service(status: reply.statusCode, code: "HTTP\(reply.statusCode)", message: "") }
    }

    func call(_ method: String, path: String, query: [(String,String)] = [], headers: [String:String] = [:], data: Data? = nil,
                      progress: @escaping @Sendable (Int64) -> Void = { _ in }) async throws -> (Data,HTTPURLResponse) {
        let request = try await request(method, path: path, query: query, headers: headers)
        let (body, response) = try await http.response(request, uploading: data, progress: progress)
        try requireSuccess(response)
        return (body, response)
    }
}
