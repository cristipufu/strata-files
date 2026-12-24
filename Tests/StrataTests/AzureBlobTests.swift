import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import StrataConnections
@testable import StrataFiles
@testable import StrataModel

extension S3Tests {
    private func azureCredentials() throws -> AzureBlobCredentials {
        try AzureBlobCredentials(connectionString: "DefaultEndpointsProtocol=https;AccountName=strata;AccountKey=" +
                                 Data(repeating: 3, count: 64).base64EncodedString() + ";EndpointSuffix=core.windows.net")
    }

    private func azure() throws -> AzureBlobClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FakeS3.self]
        return try AzureBlobClient(service: AzureBlobService(credentials: azureCredentials(), configuration: config), container: "backups")
    }

    @Test func azureConnectionStringsAndBlobSASPreserveScope() throws {
        let credentials = try azureCredentials()
        #expect(credentials.endpoint.absoluteString == "https://strata.blob.core.windows.net")
        let secret = Data(repeating: 3, count: 64).base64EncodedString()
        for value in ["DefaultEndpointsProtocol=http;AccountName=strata;AccountKey=" + secret,
                      "AccountName=strata;AccountKey=" + secret + ";BlobEndpoint=https://user:pass@somewhere.test",
                      "AccountName=strata;AccountName=other;AccountKey=" + secret, "AccountKey=invalid"] {
            #expect(throws: (any Error).self) { try AzureBlobCredentials(connectionString: value) }
        }
        let link = try azure().downloadLink(for: "project/a #.zip", expires: 3600, date: date)
        let parsed = try #require(URLComponents(url: link, resolvingAgainstBaseURL: false))
        #expect(parsed.percentEncodedPath == "/backups/project/a%20%23.zip")
        let values = Dictionary(uniqueKeysWithValues: (parsed.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        #expect(values["sp"] == "r" && values["sr"] == "b" && values["spr"] == "https")
        #expect(values["sig"] == "C0QzxCZAYKUNL9MPDXzPtaJDuJfTsPqLDZRQESVF6D4=")
        #expect(!link.absoluteString.contains(secret))
    }

    @Test func azureChecksListingAndVersionNamesByBytes() async throws {
        let client = try azure()
        FakeS3.answer = { _ in
            let names = ["Café", "Cafe\u{301}", "Café/\u{301}file", "Cafe\u{301}/keep"]
            let entries = names.enumerated().map { id, name in
                "<Blob><Name>\(name)</Name><VersionId>\(id)</VersionId><Properties><Last-Modified>Fri, 02 Jan 2026 03:04:05 GMT</Last-Modified><Content-Length>1</Content-Length></Properties></Blob>"
            }.joined()
            return (200, [:], Data("<EnumerationResults><Blobs>\(entries)</Blobs><NextMarker/></EnumerationResults>".utf8))
        }
        #expect(try await client.listAll("Café/").map(\.key) == ["Café/\u{301}file"])
        #expect(try await client.revisions(for: "Café").map(\.id) == ["0"])
    }

    @Test func azureRestoreKeepsTheOriginalWhenItChangesAndAddressesOneVersion() async throws {
        let client = try azure()
        let current = Mutex("original")
        let copies = Mutex<[URLRequest]>([])
        FakeS3.answer = { request in
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            if request.httpMethod == "HEAD" {
                let historical = query.contains { $0.name == "versionid" && $0.value == "old" }
                return (200, ["Content-Length":"1", "ETag": historical ? "\"past\"" : "\"latest\"",
                              "x-ms-version-id": historical ? "old" : current.withLock { $0 }], Data())
            }
            if request.httpMethod == "GET" {
                let entries = ["asset", "asset.bak"].map {
                    "<Blob><Name>\($0)</Name><VersionId>old</VersionId><Properties><Last-Modified>Fri, 02 Jan 2026 03:04:05 GMT</Last-Modified><Content-Length>1</Content-Length></Properties></Blob>"
                }.joined()
                return (200, [:], Data("<EnumerationResults><Blobs>\(entries)</Blobs><NextMarker/></EnumerationResults>".utf8))
            }
            if request.httpMethod == "PUT" { copies.withLock { $0.append(request) }; return (201, [:], Data()) }
            return (400, [:], Data())
        }
        let revisions = try await client.revisions(for: "asset")
        #expect(revisions.count == 1)
        let revision = try #require(revisions.first)
        let metadata = try await client.metadata(for: "asset")
        await #expect(throws: S3Error.changed) { try await client.restore(revision, key: "asset.bak", expected: metadata) }
        current.withLock { $0 = "replacement" }
        await #expect(throws: S3Error.changed) { try await client.restore(revision, key: "asset", expected: metadata) }
        #expect(copies.withLock { $0.isEmpty })
        current.withLock { $0 = "original" }
        try await client.restore(revision, key: "asset", expected: metadata)
        let sent = copies.withLock { $0 }
        #expect(sent.count == 1 && sent.first?.url?.path == "/backups/asset")
        #expect(sent.first?.value(forHTTPHeaderField: "If-Match") == "\"latest\"")
        #expect(sent.first?.value(forHTTPHeaderField: "x-ms-source-if-match") == "\"past\"")
        #expect(sent.first?.value(forHTTPHeaderField: "x-ms-copy-source")?.contains("versionid=old") == true)
    }

    @Test func azureResumesItsOwnUncommittedBlocksAndNeverDeletesAnExistingBlobOnCancel() async throws {
        let tree = try TestTree("backup")
        let source = tree.url("backup")
        let handle = try FileHandle(forWritingTo: source)
        try handle.truncate(atOffset: 32 << 20)
        try handle.close()
        let client = try azure(), owner = UUID()
        let storage = SecureStorage.Context(directory: tree.url("state"), caches: tree.url("cache"), key: SymmetricKey(size: .bits256))
        let journal = UploadJournal(storage: storage, owner: owner, mayReplace: true)
        let blocks = Mutex<[String]>([]), failed = Mutex(false), commits = Mutex<[String]>([]), deleted = Mutex(false)
        FakeS3.answer = { request in
            let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            if request.httpMethod == "HEAD" { return (200, ["ETag":"\"original\"", "Content-Length":"4"], Data()) }
            if let id = query.first(where: { $0.name == "blockid" })?.value {
                if blocks.withLock({ $0.count }) == 1, failed.withLock({ let old = $0; $0 = true; return !old }) { return (503, [:], Data()) }
                blocks.withLock { $0.append(id) }
                return (201, [:], Data())
            }
            if request.httpMethod == "GET" {
                let items = blocks.withLock { $0 }.map { "<Block><Name>\($0)</Name><Size>8388608</Size></Block>" }.joined()
                return (200, [:], Data("<BlockList><UncommittedBlocks>\(items)</UncommittedBlocks></BlockList>".utf8))
            }
            if request.httpMethod == "PUT" { commits.withLock { $0.append(request.value(forHTTPHeaderField: "If-Match") ?? "") }; return (201, [:], Data()) }
            if request.httpMethod == "DELETE" { deleted.withLock { $0 = true } }
            return (405, [:], Data())
        }
        await #expect(throws: (any Error).self) { try await client.upload(source, to: "backup", journal: journal, stop: StopFlag(), progress: { _ in }) }
        #expect(blocks.withLock { $0.count } == 1)
        try await azure().upload(source, to: "backup", journal: journal, stop: StopFlag(), progress: { _ in })
        #expect(blocks.withLock { $0.count == 4 && Set($0).count == 4 })
        #expect(commits.withLock { $0 } == ["\"original\""])
        try await client.discardUpload(source, key: "backup", journal: journal)
        #expect(!deleted.withLock { $0 })
    }
}

extension S3Tests {
    @Test func azureNewSmallUploadRefusesANameTakenAfterConfirmation() async throws {
        let bucket = try azure(), files = try TestTree("selected")
        let requested = Mutex(false)
        FakeS3.answer = { request in
            requested.withLock { $0 = true }
            guard request.value(forHTTPHeaderField: "If-None-Match") == "*" else { return (200, [:], Data()) }
            return (412, [:], Data())
        }
        await #expect(throws: (any Error).self) {
            try await bucket.upload(files.url("selected"), to: "selected", mayReplace: false, journal: nil, stop: StopFlag(), progress: { _ in })
        }
        #expect(requested.withLock { $0 })
    }
}

extension S3Tests {
    @Test func azurePagesAndDirectConnectionsUseTheCorrectContainerScope() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FakeS3.self]
        let service = try AzureBlobService(credentials: azureCredentials(), configuration: config)
        let account = ObjectAccountBackend(client: service)
        let calls = Mutex<[String]>([])
        FakeS3.answer = { request in
            guard let url = request.url, request.value(forHTTPHeaderField: "Authorization")?.hasPrefix("SharedKey strata:") == true
            else { return (401, [:], Data()) }
            calls.withLock { $0.append(url.path) }
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            if url.path == "/" {
                #expect(query.contains(URLQueryItem(name: "maxresults", value: "1000")))
                if query.contains(URLQueryItem(name: "prefix", value: "denied")) { return (403, [:], Data()) }
                let more = !query.contains(URLQueryItem(name: "marker", value: "a+/="))
                let name = more ? "backup" : "$web"
                let xml = "<EnumerationResults><Containers><Container><Name>\(name)</Name></Container></Containers><NextMarker>\(more ? "a+/=" : "")</NextMarker></EnumerationResults>"
                return (200, [:], Data(xml.utf8))
            }
            return (200, [:], Data("<EnumerationResults><Blobs/></EnumerationResults>".utf8))
        }
        let first = try await account.page(prefix: "", after: nil)
        #expect(first.buckets.map(\.name) == ["backup"] && calls.withLock { $0.count } == 1)
        let next = try await account.page(prefix: "", after: first.next)
        #expect(next.buckets.map(\.name) == ["$web"] && next.next == nil)
        #expect(try await account.list("/$web").isEmpty)
        #expect(try await account.downloadLink(for: "/$web/asset", expires: 60).path == "/$web/asset")
        await #expect(throws: (any Error).self) { _ = try await account.page(prefix: "denied", after: nil) }
        let direct = try service.backend(for: "limited")
        #expect(try await direct.list("/").isEmpty)
        #expect(calls.withLock { $0 } == ["/", "/", "/$web", "/", "/limited"])
        account.close()
        await #expect(throws: CancellationError.self) { _ = try await direct.list("/") }
    }
}
