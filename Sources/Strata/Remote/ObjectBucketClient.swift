import Foundation

/// Object stores compare the bytes in a key. A version listing uses a prefix query too, but
/// versions of a neighboring key must never be offered for the inspected object.
nonisolated enum ObjectListing {
    case children, descendants, versions

    func includes(_ key: String, prefix: String) -> Bool {
        switch self {
        case .children, .descendants: key.utf8.starts(with: prefix.utf8)
        case .versions: key.utf8.elementsEqual(prefix.utf8)
        }
    }
}

nonisolated extension S3Item {
    func relative(to prefix: String) -> Substring? {
        guard ObjectListing.descendants.includes(key, prefix: prefix) else { return nil }
        return Substring(key.utf8.dropFirst(prefix.utf8.count))
    }
}

/// A bucket's object operations. The browser maps folders to prefixes and protects the bucket root once for all providers.
nonisolated protocol ObjectBucketClient: AnyObject, Sendable {
    var isOpen: Bool { get }
    func close()
    func list(_ prefix: String) async throws -> [S3Item]
    func listAll(_ prefix: String) async throws -> [S3Item]
    func head(_ key: String) async throws -> S3Item?
    func stream(_ key: String, limit: Int64, stop: StopFlag, consume: @escaping @Sendable (Data) async throws -> Void) async throws
    func receive(_ source: UploadPayload, key: String, mayReplace: Bool, stop: StopFlag, progress: @escaping @Sendable (Int64) -> Void) async throws
    func download(_ key: String, to destination: URL, limit: Int64, progress: @escaping @Sendable (Int64) -> Void, stop: StopFlag) async throws
    func upload(_ source: URL, to key: String, mayReplace: Bool?, journal: UploadJournal?, stop: StopFlag, progress: @escaping @Sendable (Int64) -> Void) async throws
    func discardUpload(_ source: URL, key: String, journal: UploadJournal) async throws
    func makeFolder(_ prefix: String) async throws
    func copyForMove(_ key: String, to newKey: String) async throws -> ObjectMetadata
    func removeCopied(_ source: ObjectMetadata) async throws
    func delete(_ key: String) async throws
    func downloadLink(for key: String, expires: Int, date: Date) throws -> URL
    func metadata(for key: String) async throws -> ObjectMetadata
    func revisions(for key: String) async throws -> [ObjectRevision]
    func restore(_ revision: ObjectRevision, key: String, expected: ObjectMetadata) async throws
}

/// Object stores enforce the user's replacement choice in the request that publishes the bytes.
nonisolated enum ObjectWriteCondition {
    case unrestricted, absent, matching(String)

    var headers: [String: String] {
        switch self {
        case .unrestricted: [:]
        case .absent: ["If-None-Match": "*"]
        case .matching(let tag): ["If-Match": tag]
        }
    }

    var generation: [(String, String)] {
        switch self {
        case .unrestricted: []
        case .absent: [("ifGenerationMatch", "0")]
        case .matching(let value): [("ifGenerationMatch", value)]
        }
    }

    static func resolve(mayReplace: Bool?, current: () async throws -> String?) async throws -> Self {
        guard let mayReplace else { return .unrestricted }
        guard mayReplace, let version = try await current() else { return .absent }
        return .matching(version)
    }
}
