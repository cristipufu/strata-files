import CNativeReaders
import Foundation

nonisolated struct ObjectLocation: Equatable, Sendable {
    let host: String
    let port: Int?
    let bucket: String
    let key: String

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.host == rhs.host && lhs.port == rhs.port && lhs.bucket == rhs.bucket && lhs.key.utf8.elementsEqual(rhs.key.utf8)
    }
}

/// A selected revision stays bound to its object, including while its list is on screen.
package nonisolated struct ObjectRevision: Equatable, Sendable {
    let object: ObjectLocation
    package let id: String
    package let modified: Date
    package let size: Int64
    package let isLatest: Bool
}

package nonisolated struct ObjectMetadata: Sendable {
    let object: ObjectLocation
    package let headers: [String: String]
    let etag: String?
    let version: String?
}

/// Reads direct scalar children of S3 records without resolving entities or building a document tree.
nonisolated final class S3Records: NSObject, XMLParserDelegate {
    private let root: String
    private let recordNames: Set<String>
    private let parent: [String]
    private let maximumRecords: Int
    private var stack: [String] = []
    private var text = ""
    private var record: [String: String] = [:]
    private var valid = true
    private var finished = false
    private(set) var fields: [String: String] = [:]
    private(set) var records: [(String, [String: String])] = []

    private init(root: String, records: Set<String>, inside parent: [String], maximumRecords: Int) {
        self.parent = [root] + parent
        self.maximumRecords = maximumRecords
        self.root = root
        recordNames = records
    }

    static func parse(_ body: Data, root: String, records: Set<String> = [], inside parent: [String] = [], maximumRecords: Int = 1000) throws -> S3Records {
        guard body.count <= S3Client.maxBody, !declaresDocumentType(body) else { throw S3Error.badResponse }
        let result = S3Records(root: root, records: records, inside: parent, maximumRecords: maximumRecords)
        let parser = XMLParser(data: body)
        parser.shouldResolveExternalEntities = false
        parser.delegate = result
        guard (try? STXMLReader.parse(parser)) != nil, result.valid, result.finished else { throw S3Error.badResponse }
        return result
    }

    private func refuse(_ parser: XMLParser) {
        valid = false
        parser.abortParsing()
    }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
                attributes: [String: String] = [:]) {
        guard stack.count < 24, !stack.isEmpty || name == root else { return refuse(parser) }
        stack.append(name)
        text = ""
        if stack.count == parent.count + 1, stack.starts(with: parent), recordNames.contains(name) { record = [:] }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard text.utf8.count + string.utf8.count <= 16_384 else { return refuse(parser) }
        text += string
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        guard stack.popLast() == name else { return refuse(parser) }
        if stack.count == parent.count + 1, stack.starts(with: parent), recordNames.contains(stack[parent.count]) {
            guard record.count < 64, record.updateValue(text, forKey: name) == nil else { return refuse(parser) }
        } else if stack == parent, recordNames.contains(name) {
            guard records.count < maximumRecords else { return refuse(parser) }
            records.append((name, record))
        } else if stack.count == 1 {
            guard fields.count < 64, fields.updateValue(text, forKey: name) == nil else { return refuse(parser) }
        } else if stack.isEmpty { finished = true }
        text = ""
    }
}

nonisolated extension S3Client {
    func location(_ key: String) -> ObjectLocation {
        ObjectLocation(host: host, port: port, bucket: bucket, key: key)
    }

    func metadata(for key: String) async throws -> ObjectMetadata {
        try await metadata(key, version: nil)
    }

    func metadata(_ key: String, version: String?) async throws -> ObjectMetadata {
        let (_, response) = try await checkedRequest("HEAD", key: key, query: version.map { [("versionId", $0)] } ?? [])
        var headers: [String: String] = [:]
        let standard = ["content-type", "cache-control", "content-length", "content-disposition", "content-encoding",
                        "last-modified", "etag", "expires", "content-language", "x-amz-storage-class", "x-amz-version-id",
                        "x-amz-server-side-encryption", "x-amz-server-side-encryption-aws-kms-key-id", "x-amz-website-redirect-location"]
        for (field, value) in response.allHeaderFields {
            guard let name = (field as? String)?.lowercased(), let value = value as? String,
                  standard.contains(name) || name.hasPrefix("x-amz-meta-") else { continue }
            headers[name] = value
        }
        return ObjectMetadata(object: location(key), headers: headers, etag: headers["etag"], version: headers["x-amz-version-id"])
    }

    func revisions(for key: String) async throws -> [ObjectRevision] {
        let whole = ISO8601DateFormatter(), fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var result: [ObjectRevision] = []
        var ids = Set<String>(), markers = Set<String>()
        var marker: String?
        repeat {
            var query = [("versions", ""), ("prefix", key)]
            if let marker { query += [("key-marker", key), ("version-id-marker", marker)] }
            let (body, _) = try await checkedRequest("GET", key: "", query: query)
            let page = try S3Records.parse(body, root: "ListVersionsResult", records: ["Version", "DeleteMarker", "CommonPrefixes"])
            for (kind, fields) in page.records where kind == "Version" {
                guard let name = fields["Key"], ObjectListing.versions.includes(name, prefix: key) else { continue }
                guard let id = fields["VersionId"], !id.isEmpty, ids.insert(id).inserted,
                      let stamp = fields["LastModified"], let date = fractional.date(from: stamp) ?? whole.date(from: stamp),
                      let size = fields["Size"].flatMap(Int64.init), size >= 0,
                      let latest = fields["IsLatest"].flatMap(Bool.init) else { throw S3Error.badResponse }
                result.append(ObjectRevision(object: location(key), id: id, modified: date, size: size, isLatest: latest))
            }
            guard let truncated = page.fields["IsTruncated"].flatMap(Bool.init) else { throw S3Error.badResponse }
            if !truncated { break }
            guard let nextKey = page.fields["NextKeyMarker"] else { throw S3Error.badResponse }
            if !nextKey.utf8.elementsEqual(key.utf8) { break }
            guard let next = page.fields["NextVersionIdMarker"], !next.isEmpty, markers.insert(next).inserted,
                  markers.count < 100 else { throw S3Error.badResponse }
            marker = next
        } while marker != nil
        return result
    }

    func restore(_ revision: ObjectRevision, key: String, expected: ObjectMetadata) async throws {
        guard !key.isEmpty, revision.object == location(key), expected.object == revision.object, !revision.isLatest, !revision.id.isEmpty, revision.id != "null",
              let etag = expected.etag, !etag.isEmpty else { throw S3Error.changed }
        let current = try await metadata(for: key)
        guard expected.version == current.version, etag == current.etag else { throw S3Error.changed }
        let source = "/" + bucket + "/" + S3Signer.encode(key, keepSlash: true) + "?versionId=" + S3Signer.encode(revision.id, keepSlash: false)
        if revision.size > 5 << 30 {
            let previous = try await metadata(key, version: revision.id)
            guard previous.version == revision.id else { throw S3Error.changed }
            try await multipartCopy(previous, from: source, to: key, condition: ["If-Match": etag])
        } else {
            let (body, _) = try await checkedRequest("PUT", key: key, headers: ["x-amz-copy-source": source, "If-Match": etag])
            let copied = try S3Records.parse(body, root: "CopyObjectResult")
            guard copied.fields["ETag"]?.isEmpty == false else { throw S3Error.badResponse }
        }
    }
}
