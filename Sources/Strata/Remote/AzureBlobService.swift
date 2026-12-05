import Foundation

/// One authenticated transport for the storage account and its container views.
nonisolated final class AzureBlobService: ObjectAccountClient {
    let provider = RemoteServer.Kind.azure
    let auth: AzureBlobSigning
    let http: ObjectHTTP

    init(credentials: AzureBlobCredentials, configuration: URLSessionConfiguration = .ephemeral) {
        auth = AzureBlobSigning(credentials: credentials)
        http = ObjectHTTP(configuration: configuration)
    }

    var isOpen: Bool { http.isOpen }
    func close() { http.close() }

    func openBucket(_ bucket: ObjectBucket) throws -> any ObjectBucketClient {
        try AzureBlobClient(service: self, container: bucket.name)
    }

    func bucketPage(prefix: String, after token: String?) async throws -> ObjectBucketPage {
        var query = [("comp", "list"), ("maxresults", String(ObjectBucketPage.limit)), ("include", "system")]
        if !prefix.isEmpty { query.append(("prefix", prefix)) }
        if let token { query.append(("marker", token)) }
        let (body, _) = try await call("GET", container: "", key: "", query: query)
        return try BucketListXML.parse(body, format: .azure)
    }

    func address(container: String, key: String, query: [(String, String)] = []) throws -> URL {
        guard var parts = URLComponents(url: auth.credentials.endpoint, resolvingAgainstBaseURL: false) else { throw S3Error.badResponse }
        parts.percentEncodedPath = "/" + container + (key.isEmpty ? "" : "/" + S3Signer.encode(key, keepSlash: true))
        parts.percentEncodedQuery = query.isEmpty ? nil : S3Signer.canonicalQuery(query)
        guard let url = parts.url else { throw S3Error.badResponse }
        return url
    }

    func request(_ method: String, container: String, key: String, query: [(String, String)] = [], headers: [String: String] = [:],
                         length: Int? = nil) throws -> URLRequest {
        var request = URLRequest(url: try address(container: container, key: key, query: query))
        request.httpMethod = method
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        if let length { request.setValue(String(length), forHTTPHeaderField: "Content-Length") }
        try auth.sign(&request)
        return request
    }

    @discardableResult
    func call(_ method: String, container: String, key: String, query: [(String, String)] = [], headers: [String: String] = [:], data: Data? = nil,
                      progress: @escaping @Sendable (Int64) -> Void = { _ in }) async throws -> (Data, HTTPURLResponse) {
        let request = try request(method, container: container, key: key, query: query, headers: headers, length: data?.count)
        let (body, response) = try await http.response(request, uploading: data, progress: progress)
        guard (200..<300).contains(response.statusCode) else {
            let code = response.value(forHTTPHeaderField: "x-ms-error-code") ?? "HTTP\(response.statusCode)"
            throw S3Error.service(status: response.statusCode, code: code, message: "")
        }
        return (body, response)
    }
}
