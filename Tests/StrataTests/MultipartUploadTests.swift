import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import StrataFiles
@testable import StrataModel

extension S3Tests {
    /// The simulated service keeps accepted parts across two fresh clients, as a real bucket does across a relaunch.
    @Test func multipartRetryUsesOnlyItsAcceptedPartsAndPublishesConditionally() async throws {
        let tree = try TestTree()
        let source = tree.url("backup")
        try Data(repeating: 0x32, count: 32 << 20).write(to: source)
        let storage = SecureStorage.Context(directory: tree.url("state"), caches: tree.url("cache"), key: SymmetricKey(size: .bits256))
        let owner = UUID()
        let first = client(), bucket = first.bucket
        let sent = Mutex<[Int]>([])
        let commits = Mutex<[String]>([])
        let interrupted = Mutex(false)
        let xml: @Sendable (String) -> (Int, [String: String], Data) = { (200, [:], Data($0.utf8)) }
        FakeS3.answer = { request in
            let query = URLComponents(url: request.url ?? source, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let id = query.first { $0.name == "uploadId" }?.value
            if request.httpMethod == "HEAD" { return (404, [:], Data()) }
            if query.contains(where: { $0.name == "uploads" }) {
                return xml("<InitiateMultipartUploadResult><Bucket>\(bucket)</Bucket><Key>backup</Key><UploadId>ours</UploadId></InitiateMultipartUploadResult>")
            }
            guard id == "ours", request.url?.lastPathComponent == "backup" else { return (400, [:], Data()) }
            if request.httpMethod == "PUT", let number = query.first(where: { $0.name == "partNumber" })?.value.flatMap(Int.init) {
                sent.withLock { $0.append(number) }
                if number == 2, interrupted.withLock({ let was = $0; $0 = true; return !was }) { return (503, [:], Data()) }
                return (200, ["ETag": "\"p\(number)\""], Data())
            }
            if request.httpMethod == "GET" {
                return xml("<ListPartsResult><Bucket>\(bucket)</Bucket><Key>backup</Key><UploadId>ours</UploadId><IsTruncated>false</IsTruncated><Part><PartNumber>1</PartNumber><Size>8388608</Size><ETag>\"p1\"</ETag></Part></ListPartsResult>")
            }
            if request.httpMethod == "POST" {
                commits.withLock { $0.append(request.value(forHTTPHeaderField: "If-None-Match") ?? "") }
                return xml("<CompleteMultipartUploadResult><Bucket>\(bucket)</Bucket><Key>backup</Key><ETag>\"done\"</ETag></CompleteMultipartUploadResult>")
            }
            return (405, [:], Data())
        }
        let journal = UploadJournal(storage: storage, owner: owner, mayReplace: false)
        await #expect(throws: S3Error.service(status: 503, code: "HTTP503", message: "")) { try await first.upload(source, to: "backup", journal: journal) }
        first.close()
        #expect(commits.withLock { $0 }.isEmpty)
        let reopened = client()
        let reopenedJournal = UploadJournal(storage: storage, owner: owner, mayReplace: false)
        try await reopened.upload(source, to: "backup", journal: reopenedJournal)
        #expect(sent.withLock { $0 } == [1, 2, 2, 3, 4])
        #expect(commits.withLock { $0 } == ["*"])
    }

    @Test func multipartRefusesUnapprovedDestinationAndDoesNotFollowSourceLinks() async throws {
        let tree = try TestTree()
        let source = tree.url("backup")
        try Data().write(to: source)
        let handle = try FileHandle(forWritingTo: source)
        try handle.truncate(atOffset: 20 << 30)
        try handle.close()
        try FileManager.default.createSymbolicLink(at: tree.url("link"), withDestinationURL: source)
        let storage = SecureStorage.Context(directory: tree.url("state"), caches: tree.url("cache"), key: SymmetricKey(size: .bits256))
        let requests = Mutex<[String]>([])
        FakeS3.answer = { request in
            requests.withLock { $0.append(request.httpMethod ?? "") }
            return (200, ["ETag": "\"theirs\""], Data())
        }
        let client = client(), journal = UploadJournal(storage: storage, owner: UUID(), mayReplace: false)
        await #expect(throws: (any Error).self) { try await client.upload(tree.url("link"), to: "backup", journal: journal) }
        #expect(requests.withLock { $0 }.isEmpty)
        await #expect(throws: RemoteError.exists("backup")) { try await client.upload(source, to: "backup", journal: journal) }
        #expect(requests.withLock { $0 } == ["HEAD"])
        #expect(try source.resourceValues(forKeys: [.fileSizeKey]).fileSize == 20 << 30)
    }
}

extension S3Tests {
    @Test func resumesTwentyGiBAcrossPartsPagesAndDoesNotRepublishAfterCompletion() async throws {
        let tree = try TestTree("backup")
        let source = tree.url("backup")
        let bytes: UInt64 = 20 << 30
        let chunk = 8 << 20, total = 2560
        let handle = try FileHandle(forWritingTo: source)
        try handle.truncate(atOffset: bytes)
        try handle.close()
        let storage = SecureStorage.Context(directory: tree.url("state"), caches: tree.url("cache"), key: SymmetricKey(size: .bits256))
        let ticket = UUID(), first = client()
        let journal = UploadJournal(storage: storage, owner: ticket, mayReplace: true)
        do {
            let lease = try #require(try first.lease(for: source, key: "backup", journal: journal))
            try lease.save(UploadReceipt(publicationID: UUID(), uploadID: "pending", fingerprint: UploadSource(source).fingerprint,
                                         partSize: chunk, destinationETag: "\"original\""))
        }
        let operations = Mutex<[String]>([])
        let bucket = first.bucket
        FakeS3.answer = { request in
            let query = URLComponents(url: request.url ?? source, resolvingAgainstBaseURL: false)?.queryItems ?? []
            guard query.contains(where: { $0.name == "uploadId" && $0.value == "pending" }) else { return (400, [:], Data()) }
            switch request.httpMethod {
            case "GET":
                let marker = query.first(where: { $0.name == "part-number-marker" })?.value.flatMap(Int.init) ?? 0
                guard [0, 1000, 2000].contains(marker) else { return (400, [:], Data()) }
                operations.withLock { $0.append("list \(marker)") }
                let last = min(marker + 1000, total - 1)
                let parts = ((marker + 1)...last).map { "<Part><PartNumber>\($0)</PartNumber><ETag>\"p\($0)\"</ETag><Size>\(chunk)</Size></Part>" }.joined()
                let result = "<ListPartsResult><Bucket>\(bucket)</Bucket><Key>backup</Key><UploadId>pending</UploadId><IsTruncated>\(last < total - 1)</IsTruncated><NextPartNumberMarker>\(last)</NextPartNumberMarker>\(parts)</ListPartsResult>"
                return (200, [:], Data(result.utf8))
            case "PUT":
                guard query.contains(where: { $0.name == "partNumber" && $0.value == String(total) }) else { return (400, [:], Data()) }
                operations.withLock { $0.append("last part") }
                return (200, ["ETag": "\"last\""], Data())
            case "POST":
                operations.withLock { $0.append(request.value(forHTTPHeaderField: "If-Match") ?? "") }
                return (200, [:], Data("<CompleteMultipartUploadResult><Bucket>\(bucket)</Bucket><Key>backup</Key><ETag>\"ok\"</ETag></CompleteMultipartUploadResult>".utf8))
            default: return (405, [:], Data())
            }
        }
        let recovered = UploadJournal(storage: storage, owner: ticket, mayReplace: true)
        try await client().upload(source, to: "backup", journal: recovered)
        try await client().upload(source, to: "backup", journal: recovered)
        #expect(operations.withLock { $0 } == ["list 0", "list 1000", "list 2000", "last part", "\"original\""])
    }
}
