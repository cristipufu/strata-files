import Foundation
import Synchronization
import Testing
@testable import StrataFiles

extension S3Tests {
    @Test func largeVersionRestoreCopiesOnlyTheSelectedObjectAndVersion() async throws {
        let client = client(), key = "a/b #", size: Int64 = 20 << 30
        let location = client.location(key)
        let expected = ObjectMetadata(object: location, headers: [:], etag: "\"new\"", version: "current")
        let older = ObjectRevision(object: location, id: "previous", modified: Date(), size: size, isLatest: false)
        let parts = Mutex<[String]>([])
        FakeS3.answer = { request in
            let q = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let has: (String) -> Bool = { name in q.contains { $0.name == name } }
            #expect(request.url?.path == "/a/b #")
            if request.httpMethod == "HEAD" {
                let prior = has("versionId")
                return (200, ["ETag": prior ? "\"old\"" : "\"new\"", "x-amz-version-id": prior ? "previous" : "current",
                              "Content-Length": String(size), "Content-Type":"text/plain"], Data())
            }
            if has("tagging") { return (200, [:], Data("<Tagging><TagSet><Tag><Key>a</Key><Value>b</Value></Tag></TagSet></Tagging>".utf8)) }
            if has("uploads") {
                #expect(request.value(forHTTPHeaderField: "Content-Type") == "text/plain")
                #expect(request.value(forHTTPHeaderField: "x-amz-tagging") == "a=b")
                return (200, [:], Data("<InitiateMultipartUploadResult><Bucket>my-bucket</Bucket><Key>a/b #</Key><UploadId>fixture</UploadId></InitiateMultipartUploadResult>".utf8))
            }
            if has("partNumber") {
                #expect(request.value(forHTTPHeaderField: "x-amz-copy-source") == "/my-bucket/a/b%20%23?versionId=previous")
                #expect(request.value(forHTTPHeaderField: "x-amz-copy-source-if-match") == "\"old\"")
                parts.withLock { $0.append(request.value(forHTTPHeaderField: "x-amz-copy-source-range") ?? "") }
                return (200, [:], Data("<CopyPartResult><ETag>&quot;part&quot;</ETag></CopyPartResult>".utf8))
            }
            #expect(request.httpMethod == "POST" && request.value(forHTTPHeaderField: "If-Match") == "\"new\"")
            return (200, [:], Data("<CompleteMultipartUploadResult><Bucket>my-bucket</Bucket><Key>a/b #</Key><ETag>final</ETag></CompleteMultipartUploadResult>".utf8))
        }
        try await client.restore(older, key: key, expected: expected)
        let ranges = parts.withLock { $0 }
        #expect(ranges.count == 320)
        #expect(ranges.first == "bytes=0-67108863" && ranges.last == "bytes=21407727616-21474836479")
    }

    @Test func changingAParentToALinkInvalidatesTheCloudUpload() throws {
        let tree = try TestTree("owned/file", "elsewhere/file")
        let original = try UploadSource(tree.url("owned/file"))
        try FileManager.default.moveItem(at: tree.url("owned"), to: tree.url("moved"))
        try FileManager.default.createSymbolicLink(at: tree.url("owned"), withDestinationURL: tree.url("elsewhere"))
        #expect(throws: S3Error.changed) { _ = try original.read(offset: 0, length: 1) }
        #expect(throws: (any Error).self) { _ = try UploadSource(tree.url("owned/file")) }
    }

    @Test func aReplacedSourceSurvivesAnObjectMove() async throws {
        let client = client()
        let captured = ObjectMetadata(object: client.location("original"), headers: [:], etag: "\"old\"", version: nil)
        let removed = Mutex(false)
        FakeS3.answer = { request in
            if request.httpMethod == "HEAD" { return (200, ["ETag":"\"replacement\""], Data()) }
            removed.withLock { $0 = true }
            return (204, [:], Data())
        }
        await #expect(throws: S3Error.changed) { try await client.removeCopied(captured) }
        #expect(!removed.withLock { $0 })
    }
}
