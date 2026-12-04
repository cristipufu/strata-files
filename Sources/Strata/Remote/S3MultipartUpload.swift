import CryptoKit
import Foundation

/// Multipart PUT publishes exactly once, after all numbered parts have been accepted. An interrupted attempt
/// keeps its sealed receipt and trusts only the parts listed by the service for that upload ID.
nonisolated extension S3Client {
    package static let multipartThreshold: Int64 = 32 << 20
    private static let minimumPart = 8 << 20
    private static let maximumPart = 64 << 20
    private static let maximumParts = 10_000

    func receive(_ source: UploadPayload, key: String, mayReplace: Bool, stop: StopFlag, progress: @escaping @Sendable (Int64) -> Void) async throws {
        if source.size > 0 { return try await uploadMultipart(source, key: key, lease: nil, mayReplace: mayReplace, stop: stop, progress: progress) }
        let existing = try await destinationETag(key)
        if existing != nil && !mayReplace { throw RemoteError.exists(RemotePath.name(key)) }
        try await source.verify()
        let condition = existing.map { ["If-Match": $0] } ?? ["If-None-Match": "*"]
        _ = try await uploadBytes(Data(), method: "PUT", key: key, query: [], headers: condition, progress: progress)
    }

    func uploadMultipart(_ source: UploadPayload, key: String, lease: UploadJournal.Lease?, mayReplace: Bool, stop: StopFlag,
                         progress: @escaping @Sendable (Int64) -> Void) async throws {
        let saved = try lease?.read()
        var receipt: UploadReceipt
        if let saved {
            guard saved.fingerprint == source.fingerprint, (Self.minimumPart...Self.maximumPart).contains(saved.partSize),
                  !saved.uploadID.isEmpty else { throw S3Error.changed }
            if saved.completed { progress(source.size); return }
            receipt = saved
        } else {
            let needed = (source.size - 1) / Int64(Self.maximumParts) + 1
            guard needed <= Self.maximumPart else { throw S3Error.tooLarge }
            let size = max(Self.minimumPart, Int(needed))
            let existing = try await destinationETag(key)
            if existing != nil && !mayReplace { throw RemoteError.exists(RemotePath.name(key)) }
            let publication = UUID()
            let id = try await beginMultipart(key: key, headers: ["x-amz-meta-strata-upload-id": publication.uuidString])
            receipt = UploadReceipt(publicationID: publication, uploadID: id, fingerprint: source.fingerprint, streamSize: source.size, partSize: size, destinationETag: existing)
            do { try lease?.save(receipt) }
            catch {
                try await abortAfterCancellation(key: key, id: id)
                throw error
            }
        }
        let query = [("uploadId", receipt.uploadID)]
        do {
            let previous: [Int: Part]
            do { previous = saved == nil ? [:] : try await parts(for: key, id: receipt.uploadID) }
            catch S3Error.service(status: 404, code: "NoSuchUpload", message: _) {
                let current = try await metadata(for: key)
                guard current.headers["x-amz-meta-strata-upload-id"] == receipt.publicationID.uuidString,
                      current.headers["content-length"] == String(source.size) else { throw S3Error.changed }
                receipt.completed = true
                try lease?.save(receipt)
                progress(source.size)
                return
            }
            let size = source.size
            let count = Int((size - 1) / Int64(receipt.partSize) + 1)
            guard (1...Self.maximumParts).contains(count), previous.keys.allSatisfy({ (1...count).contains($0) }) else { throw S3Error.badResponse }
            var completed: [String] = []
            for part in 1...count {
                try Task.checkCancellation()
                guard !stop.isSet else { throw CancellationError() }
                let offset = Int64(part - 1) * Int64(receipt.partSize)
                let length = Int(min(Int64(receipt.partSize), size - offset))
                let tag: String
                if let existing = previous[part] {
                    guard existing.size == length else { throw S3Error.changed }
                    tag = existing.tag
                } else {
                    let bytes = try await source.read(offset, length)
                    let (_, response) = try await uploadBytes(bytes, method: "PUT", key: key, query: query + [("partNumber", String(part))]) {
                        progress(offset + min(Int64(length), max(0, $0)))
                    }
                    guard let etag = response.value(forHTTPHeaderField: "ETag"), Self.validPartTag(etag) else { throw S3Error.badResponse }
                    tag = etag
                }
                completed.append(Self.partXML(number: part, tag: tag))
                progress(offset + Int64(length))
            }
            try Task.checkCancellation()
            try await source.verify()
            guard !stop.isSet else { throw CancellationError() }
            let condition = receipt.destinationETag.map { ["If-Match": $0] } ?? ["If-None-Match": "*"]
            try await completeMultipart(key: key, id: receipt.uploadID, parts: completed, condition: condition)
        } catch {
            if lease == nil || stop.isSet {
                try await abortAfterCancellation(key: key, id: receipt.uploadID)
                try lease?.clear()
            }
            throw error
        }
        receipt.completed = true
        try lease?.save(receipt)
    }

    func beginMultipart(key: String, headers: [String: String]) async throws -> String {
        let (body, _) = try await checkedRequest("POST", key: key, query: [("uploads", "")], headers: headers)
        let reply = try S3Records.parse(body, root: "InitiateMultipartUploadResult")
        guard reply.fields["Key"] == key, reply.fields["Bucket"] == bucket,
              let id = reply.fields["UploadId"], !id.isEmpty else { throw S3Error.badResponse }
        return id
    }

    func completeMultipart(key: String, id: String, parts: [String], condition: [String: String]) async throws {
        let document = Data(("<CompleteMultipartUpload>" + parts.joined() + "</CompleteMultipartUpload>").utf8)
        let (data, _) = try await uploadBytes(document, method: "POST", key: key, query: [("uploadId", id)],
                                               headers: condition.merging(["Content-Type": "application/xml"]) { old, _ in old })
        let reply = try S3Records.parse(data, root: "CompleteMultipartUploadResult")
        guard reply.fields["Key"] == key, reply.fields["Bucket"] == bucket, reply.fields["ETag"]?.isEmpty == false else { throw S3Error.badResponse }
    }

    static func partXML(number: Int, tag: String) -> String {
        "<Part><PartNumber>\(number)</PartNumber><ETag>\(xmlText(tag))</ETag></Part>"
    }

    func destinationETag(_ key: String) async throws -> String? {
        do {
            let metadata = try await metadata(for: key)
            guard let tag = metadata.etag, Self.validPartTag(tag) else { throw S3Error.badResponse }
            return tag
        } catch S3Error.service(status: 404, code: _, message: _) { return nil }
    }

    static func validPartTag(_ tag: String) -> Bool {
        tag.utf8.count <= 1024 && tag.count > 2 && tag.first == "\"" && tag.last == "\"" &&
            !tag.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    static func xmlText(_ value: String) -> String {
        value.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    private struct Part { let size: Int; let tag: String }

    private func parts(for key: String, id: String) async throws -> [Int: Part] {
        var result: [Int: Part] = [:]
        var marker = 0
        repeat {
            var query = [("uploadId", id)]
            if marker > 0 { query.append(("part-number-marker", String(marker))) }
            let (body, _) = try await checkedRequest("GET", key: key, query: query)
            let page = try S3Records.parse(body, root: "ListPartsResult", records: ["Part"])
            guard page.fields["Key"] == key, page.fields["Bucket"] == bucket, page.fields["UploadId"] == id,
                  let more = page.fields["IsTruncated"].flatMap(Bool.init) else { throw S3Error.badResponse }
            for (_, part) in page.records {
                guard let number = part["PartNumber"].flatMap(Int.init), (1...Self.maximumParts).contains(number),
                      result[number] == nil, let size = part["Size"].flatMap(Int.init), size > 0,
                      let tag = part["ETag"], Self.validPartTag(tag) else { throw S3Error.badResponse }
                result[number] = Part(size: size, tag: tag)
            }
            if !more { break }
            guard let next = page.fields["NextPartNumberMarker"].flatMap(Int.init), next > marker, next <= Self.maximumParts else { throw S3Error.badResponse }
            marker = next
        } while true
        return result
    }

    func abortUpload(key: String, id: String) async throws {
        do { _ = try await checkedRequest("DELETE", key: key, query: [("uploadId", id)]) }
        catch S3Error.service(status: 404, code: "NoSuchUpload", message: _) { }
    }

    /// The cancelling task must wait for cleanup without cancelling the abort request itself.
    private func abortAfterCancellation(key: String, id: String) async throws {
        try await Task { try await self.abortUpload(key: key, id: id) }.value
    }
}
