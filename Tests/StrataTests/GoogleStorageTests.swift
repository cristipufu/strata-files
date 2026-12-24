import CryptoKit
import Foundation
import Security
import Synchronization
import Testing
@testable import StrataConnections
@testable import StrataFiles
@testable import StrataModel

extension S3Tests {
    /// An ephemeral key generated for this test. No credential file or Keychain entry is used.
    private func googleIdentity() throws -> GoogleStorageCredentials {
        let options: [CFString: Any] = [kSecAttrKeyType:kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits:2048, kSecAttrIsPermanent:false]
        let key = try #require(SecKeyCreateRandomKey(options as CFDictionary, nil))
        let rsa = try #require(SecKeyCopyExternalRepresentation(key, nil)) as Data
        func field(_ kind: UInt8, _ body: Data) -> Data {
            var length = [UInt8]()
            var count = body.count
            while count > 0 { length.insert(UInt8(count & 255), at: 0); count /= 256 }
            let prefix: [UInt8] = body.count < 128 ? [UInt8(body.count)] : [128 + UInt8(length.count)] + length
            return Data([kind] + prefix) + body
        }
        let algorithm = Data([0x30,0x0d,0x06,0x09,0x2a,0x86,0x48,0x86,0xf7,0x0d,0x01,0x01,0x01,0x05,0])
        let pkcs8 = field(0x30, Data([2,1,0]) + algorithm + field(4,rsa))
        let json = ["type":"service_account", "project_id":"test", "client_email":"test@example.test", "private_key_id":"key",
                    "token_uri":"https://unrelated.invalid/token", "private_key":"-----BEGIN PRIVATE KEY-----\n" + pkcs8.base64EncodedString() + "\n-----END PRIVATE KEY-----\n"]
        return try GoogleStorageCredentials(json: String(decoding: JSONEncoder().encode(json), as: UTF8.self))
    }

    private func google(_ identity: GoogleStorageCredentials) throws -> GoogleStorageClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FakeS3.self]
        return try GoogleStorageClient(service: GoogleStorageService(credentials: identity, configuration: config), bucket: "backups")
    }

    @Test func googleChecksListingAndVersionNamesByBytes() async throws {
        let client = try google(googleIdentity())
        FakeS3.answer = { request in
            if request.url?.host == "oauth2.googleapis.com" { return (200, [:], Data(#"{"access_token":"fake","expires_in":3600}"#.utf8)) }
            if request.url?.query?.contains("prefix=") == true {
                let names = ["Café", "Cafe\u{301}", "Café/\u{301}file", "Cafe\u{301}/keep"]
                let entries = names.enumerated().map { id, name in
                    ["name": name, "generation": String(id), "updated": "2026-01-02T03:04:05Z", "size": "1"]
                }
                let body = ["items": entries, "prefixes": ["Café/\u{301}folder/", "Cafe\u{301}/other/"]] as [String: Any]
                return (200, [:], (try? JSONSerialization.data(withJSONObject: body)) ?? Data())
            }
            return (200, [:], Data(#"{"name":"Café","size":"42","generation":"4"}"#.utf8))
        }
        #expect(try await client.list("Café/").map(\.key) == ["Café/\u{301}file", "Café/\u{301}folder/"])
        #expect(try await client.revisions(for: "Café").map(\.id) == ["0"])
        await #expect(throws: S3Error.badResponse) { _ = try await client.metadata(for: "Cafe\u{301}") }
    }

    @Test func googleWillNotReleaseAMoveSourceForADifferentCopyDestination() async throws {
        let client = try google(googleIdentity())
        FakeS3.answer = { request in
            if request.url?.host == "oauth2.googleapis.com" { return (200, [:], Data(#"{"access_token":"fake","expires_in":3600}"#.utf8)) }
            if request.url?.path.contains("/rewriteTo/") == true {
                return (200, [:], Data(#"{"done":true,"resource":{"name":"Cafe\u0301","size":"42","generation":"4"}}"#.utf8))
            }
            return (200, [:], Data(#"{"name":"source","size":"42","generation":"3"}"#.utf8))
        }
        await #expect(throws: S3Error.badResponse) { _ = try await client.copyForMove("source", to: "Café") }
    }

    @Test func googleLinksAndRestoreStayOnTheSelectedGeneration() async throws {
        #expect(GoogleStorageCredentials.validBucket("team_assets"))
        #expect(GoogleStorageCredentials.validBucket(String(repeating: "a", count: 60) + ".example.org"))
        #expect(!GoogleStorageCredentials.validBucket("bucket/other"))
        let identity = try googleIdentity()
        let client = try google(identity)
        let link = try client.downloadLink(for: "assets/a #.zip", expires: 3600, date: date)
        #expect(link.host == "storage.googleapis.com")
        #expect(link.path(percentEncoded: true) == "/backups/assets/a%20%23.zip")
        #expect(link.query?.contains("X-Goog-Signature=") == true && !link.absoluteString.contains("PRIVATE"))
        let writes = Mutex<[String]>([])
        let json: @Sendable (String) -> (Int, [String:String], Data) = { (200, ["Content-Type":"application/json"], Data($0.utf8)) }
        FakeS3.answer = { request in
            guard let url = request.url else { return (400, [:], Data()) }
            if url.host == "oauth2.googleapis.com" { return json(#"{"access_token":"fake","expires_in":3600}"#) }
            guard url.host == "storage.googleapis.com", request.value(forHTTPHeaderField: "Authorization") == "Bearer fake" else { return (403, [:], Data()) }
            if url.path.contains("/rewriteTo/") {
                writes.withLock { $0.append(url.absoluteString) }
                return json(#"{"done":true,"resource":{"name":"a","size":"42","generation":"3"}}"#)
            }
            if url.query?.contains("versions=true") == true {
                return json(#"{"items":[{"name":"a","size":"42","generation":"1","updated":"2026-01-02T03:04:05Z"},{"name":"ab","size":"3","generation":"other"}]}"#)
            }
            return json(#"{"name":"a","size":"42","generation":"2","contentType":"image/png","etag":"current"}"#)
        }
        let meta = try await client.metadata(for: "a")
        let versions = try await client.revisions(for: "a")
        #expect(versions.map(\.id) == ["1"])
        let revision = try #require(versions.first)
        await #expect(throws: S3Error.changed) { try await client.restore(revision, key: "ab", expected: meta) }
        #expect(writes.withLock { $0.isEmpty })
        try await client.restore(revision, key: "a", expected: meta)
        let requests = writes.withLock { $0 }
        #expect(requests == ["https://storage.googleapis.com/storage/v1/b/backups/o/a/rewriteTo/b/backups/o/a?ifGenerationMatch=2&sourceGeneration=1"])
        #expect(!FakeS3.hosts.contains("unrelated.invalid"))
    }

    @Test func googleResumesAtServerOffsetAndLeavesAnExistingObjectOnCancel() async throws {
        let identity = try googleIdentity(), client = try google(identity)
        let tree = try TestTree("backup")
        let source = tree.url("backup")
        let handle = try FileHandle(forWritingTo: source)
        try handle.truncate(atOffset: 32 << 20)
        try handle.close()
        let storage = SecureStorage.Context(directory: tree.url("state"), caches: tree.url("cache"), key: SymmetricKey(size: .bits256))
        let journal = UploadJournal(storage: storage, owner: UUID(), mayReplace: true)
        let accepted = Mutex(Int64(0)), ranges = Mutex<[String]>([]), didFail = Mutex(false), deleted = Mutex(false)
        let initiation = Mutex<[String]>([])
        let published = Mutex("")
        let session = "https://storage.googleapis.com/upload/storage/v1/b/backups/o?uploadType=resumable&upload_id=test"
        let size: Int64 = 32 << 20
        FakeS3.answer = { request in
            guard let url = request.url else { return (400, [:], Data()) }
            if url.host == "oauth2.googleapis.com" { return (200, [:], Data(#"{"access_token":"fake","expires_in":3600}"#.utf8)) }
            if request.httpMethod == "POST" { initiation.withLock { $0.append(url.absoluteString) }; return (200, ["Location":session], Data()) }
            if request.httpMethod == "GET" {
                let marker = published.withLock { $0 }
                let object = ["name":"backup", "generation":"12", "size":"33554432", "metadata":["strata-upload-id":marker]] as [String: Any]
                return (200, [:], (try? JSONSerialization.data(withJSONObject: object)) ?? Data())
            }
            if request.httpMethod == "DELETE" { deleted.withLock { $0 = true }; return (499, [:], Data()) }
            guard url.absoluteString == session, let range = request.value(forHTTPHeaderField: "Content-Range") else { return (400, [:], Data()) }
            ranges.withLock { $0.append(range) }
            let previous = accepted.withLock { $0 }
            if range.hasPrefix("bytes */") { return (308, ["Range":"bytes=0-\(previous - 1)"],Data()) }
            if previous > 0, didFail.withLock({ let old = $0; $0 = true; return !old }) { return (503, [:], Data()) }
            let next = accepted.withLock { $0 += 8 << 20; return $0 }
            return next == size ? (200, [:], Data()) : (308, ["Range":"bytes=0-\(next - 1)"], Data())
        }
        await #expect(throws: (any Error).self) { try await client.upload(source, to: "backup", journal: journal, stop: StopFlag(), progress: { _ in }) }
        #expect(accepted.withLock { $0 } == 8 << 20)
        // The fake final GET intentionally lacks the publication marker. A successful last chunk alone cannot claim the object.
        await #expect(throws: S3Error.changed) { try await google(identity).upload(source, to: "backup", journal: journal, stop: StopFlag(), progress: { _ in }) }
        #expect(ranges.withLock { $0.filter { $0.hasPrefix("bytes 0-") }.count } == 1)
        #expect(accepted.withLock { $0 } == size)
        #expect(initiation.withLock { $0.count == 1 && $0[0].contains("ifGenerationMatch=12") })
        #expect(!deleted.withLock { $0 })
        do {
            let lease = try journal.lease(for: client.uploadScope + ["backup", source.path])
            let receipt = try #require(try lease.read())
            published.withLock { $0 = receipt.publicationID.uuidString }
        }
        try await google(identity).upload(source, to: "backup", journal: journal, stop: StopFlag(), progress: { _ in })
        try await client.discardUpload(source, key: "backup", journal: journal)
        #expect(!deleted.withLock { $0 })
    }
}

extension S3Tests {
    @Test func googleNewSmallUploadRefusesANameTakenAfterConfirmation() async throws {
        let bucket = try google(googleIdentity()), files = try TestTree("selected")
        let requested = Mutex(false)
        FakeS3.answer = { request in
            guard let url = request.url else { return (500, [:], Data()) }
            if url.host == "oauth2.googleapis.com" { return (200, [:], Data(#"{"access_token":"fixture","expires_in":3600}"#.utf8)) }
            requested.withLock { $0 = true }
            guard URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains(URLQueryItem(name: "ifGenerationMatch", value: "0")) == true else { return (200, [:], Data()) }
            return (412, [:], Data())
        }
        await #expect(throws: (any Error).self) {
            try await bucket.upload(files.url("selected"), to: "selected", mayReplace: false, journal: nil, stop: StopFlag(), progress: { _ in })
        }
        #expect(requested.withLock { $0 })
    }
}

extension S3Tests {
    @Test func googleListsTheCredentialProjectAndOpensNamedBucketsDirectly() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FakeS3.self]
        let service = try GoogleStorageService(credentials: googleIdentity(), configuration: config)
        let account = ObjectAccountBackend(client: service), calls = Mutex<[String]>([])
        FakeS3.answer = { request in
            guard let url = request.url else { return (400, [:], Data()) }
            if url.host == "oauth2.googleapis.com" { return (200, [:], Data(#"{"access_token":"fake","expires_in":3600}"#.utf8)) }
            calls.withLock { $0.append(url.path) }
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fake")
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            if url.path == "/storage/v1/b" {
                #expect(query.contains(URLQueryItem(name: "project", value: "test")))
                if query.contains(URLQueryItem(name: "prefix", value: "denied")) { return (403, [:], Data()) }
                #expect(query.contains(URLQueryItem(name: "prefix", value: "team_")))
                let more = !query.contains(URLQueryItem(name: "pageToken", value: "+/="))
                let json = more ? #"{"kind":"storage#buckets","nextPageToken":"+/="}"# : #"{"kind":"storage#buckets","items":[{"name":"team_assets"}]}"#
                return (200, [:], Data(json.utf8))
            }
            return (200, [:], Data("{}".utf8))
        }
        let first = try await account.page(prefix: "team_", after: nil)
        #expect(first.buckets.isEmpty && calls.withLock { $0.count } == 1)
        let next = try await account.page(prefix: "team_", after: first.next)
        #expect(next.buckets.map(\.name) == ["team_assets"] && next.next == nil)
        #expect(try await account.list("/team_assets").isEmpty)
        #expect(try await account.downloadLink(for: "/team_assets/asset", expires: 60).path == "/team_assets/asset")
        await #expect(throws: (any Error).self) { _ = try await account.page(prefix: "denied", after: nil) }
        let direct = try service.backend(for: "limited")
        #expect(try await direct.list("/").isEmpty)
        #expect(calls.withLock { $0 } == ["/storage/v1/b", "/storage/v1/b", "/storage/v1/b/team_assets/o", "/storage/v1/b", "/storage/v1/b/limited/o"])
        account.close()
        await #expect(throws: CancellationError.self) { _ = try await direct.list("/") }
    }
}
