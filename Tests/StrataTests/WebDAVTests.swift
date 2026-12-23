import AVFoundation
import Foundation
import Synchronization
import Testing
@testable import Strata
@testable import StrataConnections
@testable import StrataFiles
@testable import StrataModel

/// Answers requests itself and records what was asked, so nothing leaves this Mac.
nonisolated final class WebDAVStub: URLProtocol, @unchecked Sendable {
    static let requests = Mutex<[URLRequest]>([])
    static let answer = Mutex<(@Sendable (URLRequest) -> (Int, [String: String], Data))?>(nil)

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "dav.fixture.invalid" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var request = request
        if request.httpBody == nil, let stream = request.httpBodyStream {
            stream.open(); var body = Data(); var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable { let n = stream.read(&buffer, maxLength: buffer.count); if n <= 0 { break }; body.append(buffer, count: n) }
            stream.close(); request.httpBody = body
        }
        Self.requests.withLock { $0.append(request) }
        let (status, headers, body) = Self.answer.withLock { $0 }?(request) ?? (500, [:], Data())
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Suite(.serialized) struct WebDAVTests {
    nonisolated static let listing = Data("""
        <?xml version="1.0" encoding="utf-8"?>
        <d:multistatus xmlns:d="DAV:">
          <d:response><d:href>/dav/Movies/</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
          <d:response><d:href>/dav/Movies/a%20film%20%231.mp4</d:href><d:propstat><d:prop><d:resourcetype/><d:getcontentlength>1234</d:getcontentlength>
            <d:getlastmodified>Sun, 06 Nov 1994 08:49:37 GMT</d:getlastmodified><d:getetag>"abc"</d:getetag></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat>
            <d:propstat><d:prop><d:quota-used-bytes/></d:prop><d:status>HTTP/1.1 404 Not Found</d:status></d:propstat></d:response>
          <d:response><d:href>https://dav.fixture.invalid/dav/Movies/Season%202/</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
          <d:response><d:href>/dav/Movies/Season%202/deeper.mp4</d:href><d:propstat><d:prop><d:resourcetype/></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
          <d:response><d:href>/dav/Movies/gone.mp4</d:href><d:status>HTTP/1.1 404 Not Found</d:status></d:response>
        </d:multistatus>
        """.utf8)

    private func server(_ address: String = "https://viewer@dav.fixture.invalid/dav/") throws -> RemoteServer {
        try .webdavProfile(address: address, name: "Fixture", editing: nil)
    }

    private func backend(_ server: RemoteServer) throws -> WebDAVBackend {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [WebDAVStub.self]
        return try WebDAVBackend(server: server, password: "fixture-password", configuration: configuration)
    }

    @Test func aFolderIsOneListingOfItsDirectChildren() throws {
        let base = URL(string: "https://dav.fixture.invalid/")
        let entries = try WebDAVListing.entries(Self.listing, folder: "/dav/Movies", relativeTo: base)
        #expect(entries.map(\.name) == ["a film #1.mp4", "Season 2"])
        #expect(entries[0].kind == .file && entries[0].size == 1234 && entries[0].modified == Date(timeIntervalSince1970: 784_111_777))
        #expect(entries[1].kind == .directory && entries[1].size == 0)
        #expect(try WebDAVListing.parse(Self.listing, relativeTo: base)[1].etag == "\"abc\"")
    }

    @Test func untrustedAnswersAreRefused() {
        let base = URL(string: "https://dav.fixture.invalid/")
        let foreign = Data("""
            <d:multistatus xmlns:d="DAV:"><d:response><d:href>https://elsewhere.invalid/dav/x</d:href>
            <d:propstat><d:prop><d:resourcetype/></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>
            """.utf8)
        #expect(throws: WebDAVError.badResponse) { try WebDAVListing.parse(foreign, relativeTo: base) }
        let entity = Data("<?xml version=\"1.0\"?><!DOCTYPE x [<!ENTITY e \"boom\">]><d:multistatus xmlns:d=\"DAV:\"/>".utf8)
        #expect(throws: WebDAVError.badResponse) { try WebDAVListing.parse(entity, relativeTo: base) }
        #expect(throws: WebDAVError.badResponse) { try WebDAVListing.parse(Data("<html/>".utf8), relativeTo: base) }
        // A name that can't be a file's here (a traversal) never becomes an item.
        let traversal = Data("""
            <d:multistatus xmlns:d="DAV:"><d:response><d:href>/dav/%2E%2E/</d:href>
            <d:propstat><d:prop><d:resourcetype/></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>
            """.utf8)
        #expect((try? WebDAVListing.entries(traversal, folder: "/dav", relativeTo: base))?.isEmpty == true)
    }

    @Test func addressesBecomeProfiles() throws {
        let secure = try server("dav.fixture.invalid/remote.php/dav/files/me/")
        #expect(secure.kind == .webdav && secure.plainHTTP == nil && secure.path == "/remote.php/dav/files/me" && secure.port == nil)
        #expect(secure.address == "https://dav.fixture.invalid/remote.php/dav/files/me")
        let plain = try server("http://me@nas.local:5005/")
        #expect(plain.plainHTTP == true && plain.user == "me" && plain.port == 5005 && plain.path == nil && plain.needsPassword)
        #expect(plain.address == "http://me@nas.local:5005")
        #expect(throws: RemoteServer.Problem.host) { try RemoteServer.webdavProfile(address: "https://me:secret@nas.local/", name: "", editing: nil) }
        #expect(throws: RemoteServer.Problem.host) { try RemoteServer.webdavProfile(address: "ftp://nas.local/", name: "", editing: nil) }
        #expect(throws: RemoteServer.Problem.path) { try RemoteServer.webdavProfile(address: "https://nas.local/a/../b", name: "", editing: nil) }
        #expect(plain.reachesSomewhereElse(than: { var other = plain; other.plainHTTP = nil; return other }()))
    }

    @Test func aPasswordWithoutAUserNameIsRefusedInsteadOfDropped() throws {
        #expect(throws: RemoteServer.Problem.passwordWithoutUser) {
            try RemoteServer.webdavProfile(address: "https://nas.fixture.invalid/", name: "", editing: nil, password: "secret")
        }
        #expect(try RemoteServer.webdavProfile(address: "https://nas.fixture.invalid/", name: "", editing: nil, password: "").user == nil)
        #expect(try RemoteServer.webdavProfile(address: "https://me@nas.fixture.invalid/", name: "", editing: nil, password: "secret").user == "me")
    }

    @Test func theUserFieldWinsOverTheAddress() throws {
        let typed = try RemoteServer.webdavProfile(address: "https://nas.fixture.invalid/dav/", name: "NAS", editing: nil,
                                                   user: " me ", password: "secret")
        #expect(typed.user == "me" && typed.name == "NAS" && typed.path == "/dav" && typed.needsPassword)
        #expect(try RemoteServer.webdavProfile(address: "https://old@nas.fixture.invalid/", name: "", editing: nil, user: "new").user == "new")
        #expect(try RemoteServer.webdavProfile(address: "https://old@nas.fixture.invalid/", name: "", editing: nil, user: "").user == "old")
        #expect(throws: RemoteServer.Problem.user) {
            try RemoteServer.webdavProfile(address: "https://nas.fixture.invalid/", name: "", editing: nil, user: "a b")
        }
    }

    @Test func theStartFolderFieldWinsOverTheAddress() throws {
        #expect(try RemoteServer.webdavProfile(address: "https://nas.fixture.invalid/old/", name: "", editing: nil, startFolder: "/dav/").path == "/dav")
        #expect(try RemoteServer.webdavProfile(address: "https://nas.fixture.invalid/old/", name: "", editing: nil, startFolder: " ").path == "/old")
        #expect(try RemoteServer.webdavProfile(address: "https://nas.fixture.invalid/", name: "", editing: nil, startFolder: "/").path == nil)
        #expect(throws: RemoteServer.Problem.path) {
            try RemoteServer.webdavProfile(address: "https://nas.fixture.invalid/", name: "", editing: nil, startFolder: "/a/../b")
        }
    }

    @Test func sftpAndFTPTakeTheUserFieldToo() throws {
        let sftp = try RemoteServer.sftpProfile(address: "old@fixture.invalid", name: "", startFolder: "/srv", user: "new", editing: nil, saved: [])
        #expect(sftp.user == "new" && sftp.path == "/srv")
        #expect(try RemoteServer.sftpProfile(address: "old@fixture.invalid", name: "", startFolder: "", user: "", editing: nil, saved: []).user == "old")
        let ftp = try RemoteServer.ftpProfile(address: "fixture.invalid", protection: .explicit, name: "", start: "", user: "me", editing: nil)
        #expect(ftp.user == "me" && ftp.needsPassword)
        #expect(throws: RemoteServer.Problem.user) {
            try RemoteServer.ftpProfile(address: "fixture.invalid", protection: .explicit, name: "", start: "", user: "-o", editing: nil)
        }
    }

    @Test func listingSendsOnePropfindWithTheLoginAndKeepsPathsInside() async throws {
        WebDAVStub.requests.withLock { $0 = [] }
        WebDAVStub.answer.withLock { $0 = { _ in (207, ["Content-Type": "application/xml"], Self.listing) } }
        let backend = try backend(try server())
        let entries = try await backend.list("/Movies")
        #expect(entries.map(\.name) == ["a film #1.mp4", "Season 2"])
        let sent = WebDAVStub.requests.withLock { $0 }
        #expect(sent.count == 1 && sent[0].httpMethod == "PROPFIND" && sent[0].value(forHTTPHeaderField: "Depth") == "1")
        #expect(sent[0].url?.absoluteString == "https://dav.fixture.invalid/dav/Movies/")
        #expect(sent[0].value(forHTTPHeaderField: "Authorization") == "Basic " + Data("viewer:fixture-password".utf8).base64EncodedString())
        await #expect(throws: (any Error).self) { _ = try await backend.list("/../etc") }
        #expect(WebDAVStub.requests.withLock { $0.count } == 1)
        backend.close()
        await #expect(throws: CancellationError.self) { _ = try await backend.list("/") }
    }

    @Test func rangeReadsAskForExactlyTheBytesAndTheVersionFirstSeen() async throws {
        WebDAVStub.requests.withLock { $0 = [] }
        WebDAVStub.answer.withLock { $0 = { request in
            guard request.value(forHTTPHeaderField: "If-Match") == "\"abc\"" else { return (412, [:], Data()) }
            return (206, ["Content-Range": "bytes 10-13/1234", "Content-Length": "4"], Data([1, 2, 3, 4]))
        } }
        let backend = try backend(try server())
        let stream = try await backend.read("/Movies/a film #1.mp4", range: 10...13, info: RemoteStreamInfo(size: 1234, etag: "\"abc\""))
        var body = Data()
        while let chunk = try await stream.next() { body.append(chunk) }
        #expect(body == Data([1, 2, 3, 4]))
        let sent = WebDAVStub.requests.withLock { $0 }
        #expect(sent.last?.value(forHTTPHeaderField: "Range") == "bytes=10-13")
        #expect(sent.last?.url?.absoluteString == "https://dav.fixture.invalid/dav/Movies/a%20film%20%231.mp4")
        // Replaced since it was first seen: the read fails instead of mixing two versions.
        await #expect(throws: POSIXError.self) {
            _ = try await backend.read("/Movies/a film #1.mp4", range: 10...13, info: RemoteStreamInfo(size: 1234, etag: "\"new\""))
        }
        // A server that ignores the range and sends the whole file is refused, not passed on as if it were the range.
        WebDAVStub.answer.withLock { $0 = { _ in (200, ["Content-Length": "1234"], Data(count: 1234)) } }
        await #expect(throws: WebDAVError.badResponse) {
            _ = try await backend.read("/Movies/a film #1.mp4", range: 10...13, info: RemoteStreamInfo(size: 1234, etag: nil))
        }
    }

    @Test func playerRangesAreUnderstood() throws {
        let request = try #require(MediaStreamServer.parse(Data("GET /TOKEN/film.mp4 HTTP/1.1\r\nHost: 127.0.0.1\r\nRange: bytes=100-\r\n".utf8)))
        #expect(request.token == "TOKEN" && request.method == "GET" && request.keepAlive && request.range == .from(100, through: nil))
        #expect(MediaStreamServer.ByteRange.from(100, through: nil).resolved(in: 1000) == 100...999)
        #expect(MediaStreamServer.ByteRange.from(0, through: 1).resolved(in: 1000) == 0...1)
        #expect(MediaStreamServer.ByteRange.from(900, through: 5000).resolved(in: 1000) == 900...999)
        #expect(MediaStreamServer.ByteRange.suffix(10).resolved(in: 1000) == 990...999)
        #expect(MediaStreamServer.ByteRange.from(1000, through: nil).resolved(in: 1000) == nil)
        #expect(MediaStreamServer.parse(Data("GET /T/x HTTP/1.0\r\nRange: bytes=5-2\r\n".utf8))?.range == nil)
        #expect(MediaStreamServer.parse(Data("GET /T/x HTTP/1.0\r\n".utf8))?.keepAlive == false)
        #expect(MediaStreamServer.parse(Data("nonsense".utf8)) == nil)
    }

    // MARK: - A real server (opt-in)

    /// `STRATA_WEBDAV_TEST_URL=http://user@127.0.0.1:18080/dav/ STRATA_WEBDAV_TEST_PASSWORD=…`, with a folder `many`
    /// of small files and `Movies/blob.bin` of 100 MB.
    nonisolated static var live: (String, String)? {
        let environment = ProcessInfo.processInfo.environment
        guard let url = environment["STRATA_WEBDAV_TEST_URL"], let password = environment["STRATA_WEBDAV_TEST_PASSWORD"] else { return nil }
        return (url, password)
    }

    @Test(.enabled(if: live != nil)) func aRealServerListsDownloadsAndStreams() async throws {
        let (address, password) = try #require(Self.live)
        let server = try RemoteServer.webdavProfile(address: address, name: "Live", editing: nil)
        let backend = try WebDAVBackend(server: server, password: password)
        var clock = ContinuousClock.now
        let many = try await backend.list("/many")
        print("WebDAV: listed \(many.count) items in \(ContinuousClock.now - clock)")
        #expect(many.count >= 500)
        let tree = try TestTree()
        try await backend.download("/many/f1.txt", to: tree.url("f1.txt"), limit: 64, progress: { _ in }, stop: StopFlag())
        #expect(try String(contentsOf: tree.url("f1.txt"), encoding: .utf8) == "file 1\n")

        let streams = MediaStreamServer()
        let url = try await streams.url(for: backend, path: "/Movies/blob.bin", name: "blob.bin")
        #expect(url.host == "127.0.0.1")
        var request = URLRequest(url: url)
        request.setValue("bytes=50000000-50000099", forHTTPHeaderField: "Range")
        let (part, response) = try await URLSession.shared.data(for: request)
        let http = try #require(response as? HTTPURLResponse)
        #expect(http.statusCode == 206 && part.count == 100)
        #expect(http.value(forHTTPHeaderField: "Content-Range") == "bytes 50000000-50000099/104857600")
        // Seeking to the end of a big file costs one small read, not the file.
        clock = ContinuousClock.now
        request.setValue("bytes=-4096", forHTTPHeaderField: "Range")
        let (tail, _) = try await URLSession.shared.data(for: request)
        print("WebDAV: tail of 100 MB in \(ContinuousClock.now - clock)")
        #expect(tail.count == 4096)
        // A whole read streams every byte, matching the file.
        clock = ContinuousClock.now
        let (whole, wholeResponse) = try await URLSession.shared.data(from: url)
        print("WebDAV: streamed 100 MB in \(ContinuousClock.now - clock)")
        #expect((wholeResponse as? HTTPURLResponse)?.statusCode == 200 && whole.count == 104_857_600)
        #expect(whole[50_000_000..<50_000_100] == part)
        var unknown = URLRequest(url: url.deletingLastPathComponent().deletingLastPathComponent().appending(path: "nope/blob.bin"))
        unknown.httpMethod = "GET"
        let (_, missing) = try await URLSession.shared.data(for: unknown)
        #expect((missing as? HTTPURLResponse)?.statusCode == 404)
        // AVFoundation plays from the stream the way the preview does: duration and tracks without fetching the film.
        let movie = AVURLAsset(url: try await streams.url(for: backend, path: "/Movies/test.mp4", name: "test.mp4"))
        let (duration, tracks) = try await movie.load(.duration, .tracks)
        #expect(abs(duration.seconds - 20) < 0.5 && tracks.contains { $0.mediaType == .video })
        backend.close()
    }

    /// Works in a folder of its own on the server at `STRATA_WEBDAV_TEST_URL` and removes it.
    @Test(.enabled(if: live != nil)) func aRealServerTakesChanges() async throws {
        let (address, password) = try #require(Self.live)
        let backend = try WebDAVBackend(server: .webdavProfile(address: address, name: "Live", editing: nil), password: password)
        let tree = try TestTree("local.bin", "empty")
        let bytes = Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        try bytes.write(to: tree.url("local.bin"))
        try Data().write(to: tree.url("empty"))
        let work = "/strata-test-\(UUID().uuidString)"
        func send(_ name: String, to path: String, mayReplace: Bool = false) async throws {
            try await backend.publish(tree.url(name), to: path, modified: Date(), mayReplace: mayReplace, stop: StopFlag(), progress: { _ in })
        }
        func names(_ path: String) async throws -> [String] { try await backend.list(path).map(\.name).sorted() }

        try await backend.makeFolder(work)
        await #expect(throws: (any Error).self) { try await backend.makeFolder(work) }
        try await send("empty", to: work + "/é #1 100%.bin")
        await #expect(throws: (any Error).self) { try await send("local.bin", to: work + "/é #1 100%.bin") }
        try await send("local.bin", to: work + "/é #1 100%.bin", mayReplace: true)
        #expect(try await names(work) == ["é #1 100%.bin"])
        try await backend.download(work + "/é #1 100%.bin", to: tree.url("back.bin"), limit: 3_000_000, progress: { _ in }, stop: StopFlag())
        #expect(try Data(contentsOf: tree.url("back.bin")) == bytes)

        try await backend.makeFolder(work + "/folder")
        try await backend.makeFolder(work + "/taken")
        try await backend.rename(work + "/é #1 100%.bin", to: work + "/folder/moved.bin")
        await #expect(throws: (any Error).self) { try await backend.rename(work + "/folder", to: work + "/taken") }
        try await backend.rename(work + "/folder", to: work + "/renamed")
        #expect(try await names(work) == ["renamed", "taken"])
        #expect(try await names(work + "/renamed") == ["moved.bin"])
        try await backend.remove(work + "/renamed/moved.bin")
        #expect(try await names(work + "/renamed").isEmpty)
        try await backend.remove(work)
        #expect(try await backend.kind(of: work) == nil)
        backend.close()
    }
}
