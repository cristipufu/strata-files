import CNativeReaders
import Foundation

nonisolated struct S3Bucket: Sendable {
    let name: String
    let region: String?
}

/// Only a direct Bucket inside the service's Buckets collection can become a navigable folder.
nonisolated final class S3BucketPage: NSObject, XMLParserDelegate {
    private static let root = "ListAllMyBucketsResult"
    private static let bucket = [root, "Buckets", "Bucket"]
    private(set) var buckets: [S3Bucket] = []
    private(set) var token: String?
    private var elements: [String] = []
    private var text = ""
    private var name: String?
    private var region: String?
    private var sawBuckets = false
    private var valid = true

    static func parse(_ data: Data) throws -> S3BucketPage {
        guard data.count <= S3Client.maxBody, !declaresDocumentType(data) else { throw S3Error.badResponse }
        let page = S3BucketPage()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = page
        guard (try? STXMLReader.parse(parser)) != nil, page.valid, page.sawBuckets else { throw S3Error.badResponse }
        return page
    }

    private func reject(_ parser: XMLParser) {
        valid = false
        parser.abortParsing()
    }

    func parser(_ parser: XMLParser, didStartElement element: String, namespaceURI: String?, qualifiedName: String?,
                attributes: [String: String] = [:]) {
        guard elements.count < 32, !elements.isEmpty || element == Self.root else { return reject(parser) }
        elements.append(element)
        text = ""
        if elements == [Self.root, "Buckets"] {
            guard !sawBuckets else { return reject(parser) }
            sawBuckets = true
        }
        if elements == Self.bucket { name = nil; region = nil }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard text.utf8.count + string.utf8.count <= 8192 else { return reject(parser) }
        text += string
    }

    func parser(_ parser: XMLParser, didEndElement element: String, namespaceURI: String?, qualifiedName: String?) {
        guard elements.popLast() == element else { return reject(parser) }
        if elements == Self.bucket {
            switch element {
            case "Name":
                guard name == nil, RemoteServer.isValidBucket(text) else { return reject(parser) }
                name = text
            case "BucketRegion":
                guard region == nil, RemoteServer.isValidRegion(text) else { return reject(parser) }
                region = text
            default: break
            }
        } else if elements == [Self.root, "Buckets"], element == "Bucket" {
            guard let name else { return reject(parser) }
            buckets.append(S3Bucket(name: name, region: region))
        } else if elements == [Self.root], element == "ContinuationToken" {
            guard token == nil, !text.isEmpty else { return reject(parser) }
            token = text
        }
        text = ""
    }
}

nonisolated struct S3AccountPath {
    let bucket: String
    let path: String

    init(_ absolute: String, requiresObject: Bool) throws {
        let parts = absolute.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.first == "", parts.count >= 2, RemoteServer.isValidBucket(String(parts[1])),
              parts.dropFirst(2).allSatisfy({ ContainerCopies.isSafeName(String($0)) }),
              !requiresObject || parts.count > 2 else { throw Self.protected }
        bucket = String(parts[1])
        path = "/" + parts.dropFirst(2).joined(separator: "/")
    }

    static var protected: RemoteError { .refused(String(localized: "The bucket itself can’t be changed from Strata.")) }

    func requireSameBucket(as other: Self) throws {
        guard bucket == other.bucket else {
            throw RemoteError.refused(String(localized: "Items can only be moved within one server. Copy them to this Mac first."))
        }
    }
}

/// Account connections own the directory of buckets. Once inside a bucket, the normal object backend owns all I/O.
actor S3AccountBackend: ObjectStorageBackend, RemoteRelaySource, RemoteRelayDestination {
    private let client: S3Client
    private var directory: [String: S3Bucket]?
    private var currentListing: UUID?

    init(client: S3Client) { self.client = client }
    nonisolated var isAlive: Bool { client.isOpen }
    nonisolated func close() { client.close() }
    func home() async throws -> String { "/" }

    private func buckets() async throws -> [S3Bucket] {
        let id = UUID()
        currentListing = id
        let result = try await client.listBuckets()
        try Task.checkCancellation()
        if currentListing == id {
            directory = Dictionary(result.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        }
        return result
    }

    private func entry(named name: String) async throws -> S3Bucket? {
        if let directory { return directory[name] }
        return try await buckets().first { $0.name == name }
    }

    private func backend(for route: S3AccountPath) async throws -> ObjectBucketBackend {
        guard let bucket = try await entry(named: route.bucket) else { throw S3Error.badResponse }
        return ObjectBucketBackend(client: try client.scoped(to: bucket.name, region: bucket.region))
    }

    func list(_ path: String) async throws -> [ListedEntry] {
        if path == "/" {
            return try await buckets().map {
                ListedEntry(name: $0.name, kind: .directory, size: 0, mode: 0o755, modified: nil, linkTarget: "")
            }
        }
        let route = try S3AccountPath(path, requiresObject: false)
        return try await backend(for: route).list(route.path)
    }

    func kind(of path: String) async throws -> RemoteItemKind? {
        if path == "/" { return .folder }
        let route = try S3AccountPath(path, requiresObject: false)
        if route.path == "/" {
            return try await entry(named: route.bucket) == nil ? nil : .folder
        }
        return try await backend(for: route).kind(of: route.path)
    }

    func send(_ path: String, through pipe: RemoteRelayPipe, stop: StopFlag) async throws {
        let route = try S3AccountPath(path, requiresObject: true)
        try await backend(for: route).send(route.path, through: pipe, stop: stop)
    }

    func receive(_ path: String, through pipe: RemoteRelayPipe, mayReplace: Bool, stop: StopFlag, progress: @escaping @Sendable (Int64) -> Void) async throws {
        let route = try S3AccountPath(path, requiresObject: true)
        try await backend(for: route).receive(route.path, through: pipe, mayReplace: mayReplace, stop: stop, progress: progress)
    }

    func download(_ path: String, to destination: URL, limit: Int64, progress: @escaping @Sendable (Int64) -> Void, stop: StopFlag) async throws {
        let route = try S3AccountPath(path, requiresObject: true)
        try await backend(for: route).download(route.path, to: destination, limit: limit, progress: progress, stop: stop)
    }

    func uploadObject(_ source: URL, path: String, journal: UploadJournal?, mayReplace: Bool, stop: StopFlag, progress: @escaping @Sendable (Int64) -> Void) async throws {
        let route = try S3AccountPath(path, requiresObject: true)
        try await backend(for: route).uploadObject(source, path: route.path, journal: journal, mayReplace: mayReplace, stop: stop, progress: progress)
    }

    func discardUpload(_ source: URL, path: String, journal: UploadJournal) async throws {
        let route = try S3AccountPath(path, requiresObject: true)
        try await backend(for: route).discardUpload(source, path: route.path, journal: journal)
    }

    func metadata(for path: String) async throws -> ObjectMetadata {
        let route = try S3AccountPath(path, requiresObject: true)
        return try await backend(for: route).metadata(for: route.path)
    }

    func revisions(for path: String) async throws -> [ObjectRevision] {
        let route = try S3AccountPath(path, requiresObject: true)
        return try await backend(for: route).revisions(for: route.path)
    }

    func restore(_ revision: ObjectRevision, path: String, expected: ObjectMetadata) async throws {
        let route = try S3AccountPath(path, requiresObject: true)
        try await backend(for: route).restore(revision, path: route.path, expected: expected)
    }

    func downloadLink(for path: String, expires: Int) async throws -> URL {
        let route = try S3AccountPath(path, requiresObject: true)
        return try await backend(for: route).downloadLink(for: route.path, expires: expires)
    }

    func upload(_ source: URL, to path: String, modified: Date?, progress: @escaping @Sendable (Int64) -> Void, stop: StopFlag) async throws {
        let route = try S3AccountPath(path, requiresObject: true)
        try await backend(for: route).upload(source, to: route.path, modified: modified, progress: progress, stop: stop)
    }

    func makeFolder(_ path: String) async throws {
        let route = try S3AccountPath(path, requiresObject: true)
        try await backend(for: route).makeFolder(route.path)
    }

    func rename(_ path: String, to newPath: String) async throws {
        let source = try S3AccountPath(path, requiresObject: true)
        let destination = try S3AccountPath(newPath, requiresObject: true)
        try source.requireSameBucket(as: destination)
        try await backend(for: source).rename(source.path, to: destination.path)
    }

    func remove(_ path: String) async throws {
        let route = try S3AccountPath(path, requiresObject: true)
        try await backend(for: route).remove(route.path)
    }
}
