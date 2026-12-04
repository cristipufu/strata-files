import Foundation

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
    func upload(_ source: URL, to key: String, journal: UploadJournal?, stop: StopFlag, progress: @escaping @Sendable (Int64) -> Void) async throws
    func discardUpload(_ source: URL, key: String, journal: UploadJournal) async throws
    func makeFolder(_ prefix: String) async throws
    func copy(_ key: String, to newKey: String) async throws
    func delete(_ key: String) async throws
    func downloadLink(for key: String, expires: Int, date: Date) throws -> URL
    func metadata(for key: String) async throws -> ObjectMetadata
    func revisions(for key: String) async throws -> [ObjectRevision]
    func restore(_ revision: ObjectRevision, key: String, expected: ObjectMetadata) async throws
}
