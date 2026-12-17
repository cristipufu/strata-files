import Foundation

package nonisolated struct ObjectBucket: Sendable {
    package let name: String
    let region: String?
    fileprivate var account: UUID?
    init(name: String, region: String? = nil) { self.name = name; self.region = region }
}

package nonisolated struct ObjectBucketPage: Sendable {
    static let limit = 1000
    package let buckets: [ObjectBucket]
    package let next: String?
}

nonisolated protocol ObjectAccountClient: Sendable {
    var provider: RemoteServer.Kind { get }
    var isOpen: Bool { get }
    func close()
    func bucketPage(prefix: String, after token: String?) async throws -> ObjectBucketPage
    func openBucket(_ bucket: ObjectBucket) throws -> any ObjectBucketClient
}

nonisolated extension ObjectAccountClient {
    func backend(for name: String) throws -> any RemoteBackend {
        if name.isEmpty { return ObjectAccountBackend(client: self) }
        return try ObjectBucketBackend(client: openBucket(ObjectBucket(name: name)))
    }


}

nonisolated struct ObjectAccountPath {
    let bucket: String
    let path: String

    init(_ absolute: String, provider: RemoteServer.Kind, requiresObject: Bool) throws {
        let parts = absolute.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.first == "", parts.count >= 2, provider.acceptsBucket(String(parts[1])),
              parts.dropFirst(2).allSatisfy({ ContainerCopies.isSafeName(String($0)) }),
              !requiresObject || parts.count > 2 else { throw Self.protected }
        bucket = String(parts[1])
        path = "/" + parts.dropFirst(2).joined(separator: "/")
    }

    static var protected: RemoteError { .refused(String(localized: "The bucket itself can’t be changed from Strata Files.")) }

    func requireSameBucket(as other: Self) throws {
        guard bucket == other.bucket else {
            throw RemoteError.refused(String(localized: "Items can only be moved within one server. Copy them to this Mac first."))
        }
    }
}

/// Account connections own the directory of buckets. Once inside a bucket, the normal object backend owns all I/O.
actor ObjectAccountBackend: ObjectStorageBackend, RemoteRelaySource, RemoteRelayDestination {
    private let client: any ObjectAccountClient
    private let identity = UUID()
    private var directory: [String: ObjectBucket] = [:]
    private var visited: [ObjectBucket] = []
    private var currentListing: UUID?

    init(client: any ObjectAccountClient) { self.client = client }
    nonisolated var isAlive: Bool { client.isOpen }
    nonisolated func close() { client.close() }
    func home() async throws -> String { "/" }

    /// The account root is virtual. A pane holds its own cursor and never creates local copies just to show a page.
    func page(prefix: String, after token: String?) async throws -> ObjectBucketPage {
        try Task.checkCancellation()
        guard client.isOpen else { throw CancellationError() }
        guard prefix.utf8.count <= 255, (token?.utf8.count ?? 0) <= 8192 else { throw S3Error.badResponse }
        let id = UUID()
        currentListing = id
        do {
            let page = try await client.bucketPage(prefix: prefix, after: token)
            try Task.checkCancellation()
            guard client.isOpen else { throw CancellationError() }
            guard page.buckets.count <= ObjectBucketPage.limit else { throw S3Error.badResponse }
            if let next = page.next {
                guard !next.isEmpty, next.utf8.count <= 8192, next != token else { throw S3Error.badResponse }
            }
            var entries: [String: ObjectBucket] = [:]
            let checked = try page.buckets.map { entry in
                var bucket = entry
                bucket.account = identity
                guard client.provider.acceptsBucket(bucket.name), bucket.name.hasPrefix(prefix),
                      entries.updateValue(bucket, forKey: bucket.name) == nil else { throw S3Error.badResponse }
                return bucket
            }
            if currentListing == id { directory = entries }
            return ObjectBucketPage(buckets: checked, next: page.next)
        } catch {
            if currentListing == id { directory.removeAll() }
            throw error
        }
    }

    /// Another pane may have turned the page. A selected row still belongs to exactly the session that returned it.
    func visit(_ entry: ObjectBucket) throws {
        guard client.isOpen, entry.account == identity else { throw CancellationError() }
        visited.removeAll { $0.name == entry.name }
        if visited.count == Self.maximumVisited { visited.removeFirst() }
        visited.append(entry)
    }

    private static let maximumVisited = 64

    private func entry(named name: String) async throws -> ObjectBucket? {
        guard client.isOpen else { throw CancellationError() }
        if let bucket = directory[name] ?? visited.last(where: { $0.name == name }) { return bucket }
        // A cold workspace restore asks the service for this name. It never walks the account to establish membership.
        return try await page(prefix: name, after: nil).buckets.first { $0.name == name }
    }

    private func route(_ path: String, requiresObject: Bool) throws -> ObjectAccountPath {
        try ObjectAccountPath(path, provider: client.provider, requiresObject: requiresObject)
    }

    private func backend(for route: ObjectAccountPath) async throws -> ObjectBucketBackend {
        guard let bucket = try await entry(named: route.bucket) else { throw S3Error.badResponse }
        return ObjectBucketBackend(client: try client.openBucket(bucket))
    }

    func list(_ path: String) async throws -> [ListedEntry] {
        if path == "/" {
            return try await page(prefix: "", after: nil).buckets.map {
                ListedEntry(name: $0.name, kind: .directory, size: 0, mode: 0o755, modified: nil, linkTarget: "")
            }
        }
        let route = try route(path, requiresObject: false)
        return try await backend(for: route).list(route.path)
    }

    func kind(of path: String) async throws -> RemoteItemKind? {
        if path == "/" { return .folder }
        let route = try route(path, requiresObject: false)
        if route.path == "/" {
            return try await entry(named: route.bucket) == nil ? nil : .folder
        }
        return try await backend(for: route).kind(of: route.path)
    }

    func send(_ path: String, through pipe: RemoteRelayPipe, stop: StopFlag) async throws {
        let route = try route(path, requiresObject: true)
        try await backend(for: route).send(route.path, through: pipe, stop: stop)
    }

    func receive(_ path: String, through pipe: RemoteRelayPipe, mayReplace: Bool, stop: StopFlag, progress: @escaping @Sendable (Int64) -> Void) async throws {
        let route = try route(path, requiresObject: true)
        try await backend(for: route).receive(route.path, through: pipe, mayReplace: mayReplace, stop: stop, progress: progress)
    }

    func download(_ path: String, to destination: URL, limit: Int64, progress: @escaping @Sendable (Int64) -> Void, stop: StopFlag) async throws {
        let route = try route(path, requiresObject: true)
        try await backend(for: route).download(route.path, to: destination, limit: limit, progress: progress, stop: stop)
    }

    func uploadObject(_ source: URL, path: String, journal: UploadJournal?, mayReplace: Bool, stop: StopFlag, progress: @escaping @Sendable (Int64) -> Void) async throws {
        let route = try route(path, requiresObject: true)
        try await backend(for: route).uploadObject(source, path: route.path, journal: journal, mayReplace: mayReplace, stop: stop, progress: progress)
    }

    func discardUpload(_ source: URL, path: String, journal: UploadJournal) async throws {
        let route = try route(path, requiresObject: true)
        try await backend(for: route).discardUpload(source, path: route.path, journal: journal)
    }

    func metadata(for path: String) async throws -> ObjectMetadata {
        let route = try route(path, requiresObject: true)
        return try await backend(for: route).metadata(for: route.path)
    }

    func revisions(for path: String) async throws -> [ObjectRevision] {
        let route = try route(path, requiresObject: true)
        return try await backend(for: route).revisions(for: route.path)
    }

    func restore(_ revision: ObjectRevision, path: String, expected: ObjectMetadata) async throws {
        let route = try route(path, requiresObject: true)
        try await backend(for: route).restore(revision, path: route.path, expected: expected)
    }

    func downloadLink(for path: String, expires: Int) async throws -> URL {
        let route = try route(path, requiresObject: true)
        return try await backend(for: route).downloadLink(for: route.path, expires: expires)
    }

    func upload(_ source: URL, to path: String, modified: Date?, progress: @escaping @Sendable (Int64) -> Void, stop: StopFlag) async throws {
        let route = try route(path, requiresObject: true)
        try await backend(for: route).upload(source, to: route.path, modified: modified, progress: progress, stop: stop)
    }

    func makeFolder(_ path: String) async throws {
        let route = try route(path, requiresObject: true)
        try await backend(for: route).makeFolder(route.path)
    }

    func rename(_ path: String, to newPath: String) async throws {
        let source = try route(path, requiresObject: true)
        let destination = try route(newPath, requiresObject: true)
        try source.requireSameBucket(as: destination)
        try await backend(for: source).rename(source.path, to: destination.path)
    }

    func remove(_ path: String, progress: RemoteChangeProgress) async throws {
        let route = try route(path, requiresObject: true)
        try await backend(for: route).remove(route.path, progress: progress)
    }
}
