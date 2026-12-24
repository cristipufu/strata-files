import Foundation
import Synchronization
import Testing
@testable import StrataFiles

extension S3Tests {
    @Test func restoringAnObjectRejectsTheOtherSpellingBeforeWriting() async throws {
        let client = client(), writes = Counter()
        let name = "Café", other = "Cafe\u{301}"
        FakeS3.answer = { request in
            switch request.httpMethod {
            case "HEAD": return (200, ["ETag": "\"etag\"", "x-amz-version-id": "current"], Data())
            case "GET":
                let versions = [(name, "chosen"), (other, "other")].map { key, id in
                    "<Version><Key>\(key)</Key><VersionId>\(id)</VersionId><IsLatest>false</IsLatest><LastModified>2026-01-02T03:04:05Z</LastModified><Size>1</Size></Version>"
                }.joined()
                return (200, [:], Data("<ListVersionsResult><IsTruncated>false</IsTruncated>\(versions)</ListVersionsResult>".utf8))
            case "PUT":
                writes.add(1)
                return (200, [:], Data("<CopyObjectResult><ETag>copy</ETag></CopyObjectResult>".utf8))
            default: return (405, [:], Data())
            }
        }
        let details = try await client.metadata(for: name)
        let versions = try await client.revisions(for: name)
        #expect(versions.map(\.id) == ["chosen"])
        let old = try #require(versions.first)
        await #expect(throws: S3Error.changed) { try await client.restore(old, key: other, expected: details) }
        #expect(writes.value == 0)
    }

    @Test func restoringAnObjectVersionOnlyCopiesTheChosenRevisionOverTheInspectedObject() async throws {
        let client = client()
        let puts = Mutex<[URLRequest]>([])
        let current = Mutex("latest")
        FakeS3.answer = { request in
            guard let url = request.url else { return (400, [:], Data()) }
            switch request.httpMethod {
            case "HEAD":
                return (200, ["ETag": "\"etag\"", "x-amz-version-id": current.withLock { $0 },
                              "Content-Type": "image/png", "x-amz-meta-project": "strata", "Set-Cookie": "private"], Data())
            case "GET":
                let entries = ["asset", "asset.bak"].map {
                    "<Version><Key>\($0)</Key><VersionId>old+/=</VersionId><IsLatest>false</IsLatest><LastModified>2026-01-02T03:04:05Z</LastModified><Size>12</Size></Version>"
                }.joined()
                return (200, [:], Data("<ListVersionsResult><IsTruncated>false</IsTruncated>\(entries)</ListVersionsResult>".utf8))
            case "PUT":
                puts.withLock { $0.append(request) }
                guard url.path.hasSuffix("/asset") else { return (403, [:], Data()) }
                return (200, [:], Data("<CopyObjectResult><ETag>copy</ETag></CopyObjectResult>".utf8))
            default: return (405, [:], Data())
            }
        }
        let details = try await client.metadata(for: "asset")
        #expect(details.headers["content-type"] == "image/png")
        #expect(details.headers["x-amz-meta-project"] == "strata")
        #expect(details.headers["set-cookie"] == nil)
        let versions = try await client.revisions(for: "asset")
        #expect(versions.map(\.id) == ["old+/="])
        let version = try #require(versions.first)
        await #expect(throws: S3Error.changed) { try await client.restore(version, key: "asset.bak", expected: details) }
        current.withLock { $0 = "replacement" }
        await #expect(throws: S3Error.changed) { try await client.restore(version, key: "asset", expected: details) }
        #expect(puts.withLock { $0 }.isEmpty)
        current.withLock { $0 = "latest" }
        try await client.restore(version, key: "asset", expected: details)
        let requests = puts.withLock { $0 }
        #expect(requests.count == 1)
        #expect(requests.first?.value(forHTTPHeaderField: "If-Match") == "\"etag\"")
        #expect(requests.first?.value(forHTTPHeaderField: "x-amz-copy-source") == "/\(client.bucket)/asset?versionId=old%2B%2F%3D")
        FakeS3.answer = { request in
            if request.httpMethod == "HEAD" { return (200, ["ETag": "\"etag\"", "x-amz-version-id": "latest"], Data()) }
            return (412, [:], Data("<Error><Code>PreconditionFailed</Code></Error>".utf8))
        }
        await #expect(throws: S3Error.service(status: 412, code: "PreconditionFailed", message: "")) { try await client.restore(version, key: "asset", expected: details) }
    }

    @Test func rejectsMalformedAndRepeatingVersionPages() async throws {
        let client = client()
        for xml in ["<Error/>", "<ListVersionsResult/>", "<ListVersionsResult><IsTruncated>true</IsTruncated><NextKeyMarker>asset</NextKeyMarker><NextVersionIdMarker>repeated</NextVersionIdMarker></ListVersionsResult>",
                    "<ListVersionsResult><IsTruncated>false</IsTruncated><Version><Key>asset</Key><VersionId>x</VersionId><VersionId>y</VersionId></Version></ListVersionsResult>"] {
            FakeS3.answer = { _ in (200, [:], Data(xml.utf8)) }
            await #expect(throws: S3Error.badResponse) { try await client.revisions(for: "asset") }
        }
    }
}
