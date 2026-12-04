import Foundation

nonisolated extension S3Client {
    func copyForMove(_ key: String, to newKey: String) async throws -> ObjectMetadata {
        let captured = try await metadata(for: key)
        guard let etag = captured.etag, let size = captured.headers["content-length"].flatMap(Int64.init), size >= 0 else { throw S3Error.badResponse }
        var source = "/" + bucket + "/" + S3Signer.encode(key, keepSlash: true)
        if let version = captured.version { source += "?versionId=" + S3Signer.encode(version, keepSlash: false) }
        if size > 5 << 30 {
            try await multipartCopy(captured, from: source, to: newKey, condition: ["If-None-Match": "*"])
        } else {
            let (body, _) = try await checkedRequest("PUT", key: newKey, headers: [
                "If-None-Match": "*", "x-amz-copy-source": source, "x-amz-copy-source-if-match": etag
            ])
            let copied = try S3Records.parse(body, root: "CopyObjectResult")
            guard copied.fields["ETag"]?.isEmpty == false else { throw S3Error.badResponse }
        }
        return captured
    }

    func removeCopied(_ source: ObjectMetadata) async throws {
        let key = source.object.key
        guard source.object == location(key), let tag = source.etag else { throw S3Error.changed }
        let current = try await metadata(for: key)
        guard current.version == source.version, current.etag == tag else { throw S3Error.changed }
        _ = try await checkedRequest("DELETE", key: key, headers: ["If-Match": tag])
    }

    /// S3 can copy an object larger than 5 GiB by copying version-bound ranges into an unpublished upload.
    func multipartCopy(_ source: ObjectMetadata, from copySource: String, to key: String, condition: [String: String]) async throws {
        guard let size = source.headers["content-length"].flatMap(Int64.init), size > 0, let etag = source.etag else { throw S3Error.badResponse }
        let chunk = max(Int64(64 << 20), (size - 1) / 10_000 + 1)
        guard chunk <= 5 << 30 else { throw S3Error.tooLarge }
        let headerNames = ["content-type", "cache-control", "content-encoding", "content-disposition", "content-language", "expires",
                           "x-amz-storage-class", "x-amz-server-side-encryption", "x-amz-server-side-encryption-aws-kms-key-id", "x-amz-website-redirect-location"]
        var headers = source.headers.filter { headerNames.contains($0.key) || $0.key.hasPrefix("x-amz-meta-") }
        headers["x-amz-tagging"] = try await copyTags(source)
        let id = try await beginMultipart(key: key, headers: headers)
        let query = [("uploadId",id)]
        do {
            var parts = [String]()
            let count = Int((size - 1) / chunk + 1)
            for index in 0..<count {
                try Task.checkCancellation()
                let start = Int64(index) * chunk, end = start + min(size - start, chunk) - 1
                let (data, _) = try await checkedRequest("PUT", key: key, query: query + [("partNumber",String(index + 1))], headers: [
                    "x-amz-copy-source": copySource, "x-amz-copy-source-if-match": etag, "x-amz-copy-source-range": "bytes=\(start)-\(end)"
                ])
                let part = try S3Records.parse(data, root: "CopyPartResult")
                guard let tag = part.fields["ETag"], Self.validPartTag(tag) else { throw S3Error.badResponse }
                parts.append(Self.partXML(number: index + 1, tag: tag))
            }
            try Task.checkCancellation()
            try await completeMultipart(key: key, id: id, parts: parts, condition: condition)
        } catch {
            try await Task { try await self.abortUpload(key: key, id: id) }.value
            throw error
        }
    }

    private func copyTags(_ source: ObjectMetadata) async throws -> String? {
        let version = source.version.map { [("versionId", $0)] } ?? []
        let (data, _) = try await checkedRequest("GET", key: source.object.key, query: [("tagging","")] + version)
        let tags = try S3Records.parse(data, root: "Tagging", records: ["Tag"], inside: ["TagSet"], maximumRecords: 10)
        let values = try tags.records.map { _, item in
            guard let key = item["Key"], !key.isEmpty, let value = item["Value"] else { throw S3Error.badResponse }
            return S3Signer.encode(key, keepSlash: false) + "=" + S3Signer.encode(value, keepSlash: false)
        }
        return values.isEmpty ? nil : values.joined(separator: "&")
    }
}
