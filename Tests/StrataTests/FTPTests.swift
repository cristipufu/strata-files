import Foundation
import Synchronization
import Testing
@testable import Strata
@testable import StrataConnections
@testable import StrataFiles
@testable import StrataModel

struct FTPTests {
    private func profile(_ protection: RemoteServer.FTPProtection = .explicit) throws -> RemoteServer {
        try .ftpProfile(address: "user@fixture.invalid", protection: protection, name: "Fixture", start: "/docs", editing: nil)
    }

    @Test(arguments: RemoteServer.FTPProtection.allCases)
    func ftpKeepsTheLoginSeparateFromTheHost(_ mode: RemoteServer.FTPProtection) async throws {
        let address = "user%40example.com@fixture.invalid:2121/docs"
        let saved = try RemoteServer.ftpProfile(address: address, protection: mode, name: "Hosted", start: "", editing: nil)
        #expect(saved.user == "user@example.com" && saved.needsPassword)
        #expect(saved.address == mode.scheme + "://" + address)
        for typed in [saved.address, "user@example.com@fixture.invalid:2121/docs"] {
            let reopened = try RemoteServer.ftpProfile(address: typed, protection: mode, name: "", start: "", editing: nil, saved: [saved])
            #expect(reopened == saved)
        }

        let backend = try FTPBackend(server: saved, password: "fixture") { url, user, password, tls, listing, _ in
            #expect(user == "user@example.com" && password == "fixture")
            #expect(tls == (mode != .plain) && listing)
            #expect(url.absoluteString == (mode == .implicit ? "ftps" : "ftp") + "://fixture.invalid:2121/docs/")
        }
        defer { backend.close() }
        #expect(try await backend.list("/docs").isEmpty)
    }

    @Test(arguments: RemoteServer.FTPProtection.allCases)
    func transportChoiceAndPasswordStayOutOfFilePaths(_ mode: RemoteServer.FTPProtection) async throws {
        let server = try profile(mode)
        let calls = Mutex<[String]>([])
        let backend = try FTPBackend(server: server, password: "fixture-password") { url, user, password, tls, list, sink in
            #expect(user == "user" && password == "fixture-password" && tls == (mode != .plain))
            calls.withLock { $0.append(url.absoluteString) }
            let bytes = list ? Data("type=cdir; .\r\ntype=file;size=4;modify=20250101020304;  a #\r\ntype=dir; d\r\n".utf8) : Data([0, 1, 2, 255])
            let accepted = bytes.withUnsafeBytes { $0.baseAddress.map { sink.accept($0, count: bytes.count) } ?? false }
            #expect(accepted)
        }
        let entries = try await backend.list("/docs/")
        #expect(entries.map(\.name) == [" a #", "d"] && entries.first?.modified != nil)
        let tree = try TestTree("sibling")
        try await backend.download("/docs/ a #", to: tree.url("new"), limit: 4, progress: { _ in }, stop: StopFlag())
        #expect(try Data(contentsOf: tree.url("new")) == Data([0,1,2,255]))
        let base = (mode == .implicit ? "ftps" : "ftp") + "://fixture.invalid:\(mode.defaultPort)"
        #expect(calls.withLock { $0 } == [base + "/docs/", base + "/docs/%20a%20%23"])
        await #expect(throws: (any Error).self) { try await backend.remove("/") }
        await #expect(throws: (any Error).self) { try await backend.rename("/docs/d", to: "/docs/d/child") }
        await #expect(throws: (any Error).self) { _ = try await backend.list("/docs/../other") }
        backend.close()
        await #expect(throws: CancellationError.self) { _ = try await backend.list("/") }
        #expect(calls.withLock { $0.count } == 2 && tree.snapshot() == ["new", "sibling"])
    }

    @Test func choosingASavedAddressKeepsTheMatchingProfileAndProtection() throws {
        let saved = try profile()
        let again = try RemoteServer.ftpProfile(address: saved.address, protection: .explicit, name: "", start: "", editing: nil, saved: [saved])
        #expect(again == saved)
        let different = try RemoteServer.ftpProfile(address: "user@fixture.invalid", protection: .plain, name: "Fixture", start: "/docs", editing: nil, saved: [saved])
        #expect(different.id != saved.id)
    }

    @Test func ipv6AndControlCharactersInCredentials() async throws {
        let server = try RemoteServer.ftpProfile(address: "user+tag%40example.com@[::1]:2121", protection: .explicit, name: "", start: "", editing: nil)
        #expect(server.address == "ftpes://user+tag%40example.com@[::1]:2121")
        for password in ["before\0after", "a\rb", "a\nb"] {
            #expect(throws: (any Error).self) { try FTPBackend(server: server, password: password) }
        }
        let backend = try FTPBackend(server: server, password: "typed") { url, user, _, _, _, _ in
            #expect(user == "user+tag@example.com")
            #expect(url.absoluteString == "ftp://[::1]:2121/")
        }
        #expect(try await backend.list("/").isEmpty)
    }

    @Test func oversizedReadsRemoveOnlyTheirOwnPartialFile() async throws {
        let tree = try TestTree("untouched", "existing")
        let calls = Counter()
        let backend = try FTPBackend(server: profile(), password: "test") { _, _, _, _, _, sink in
            calls.add(1)
            let bytes = Data("long".utf8)
            _ = bytes.withUnsafeBytes { sink.accept($0.baseAddress!, count: bytes.count) }
        }
        let stop = StopFlag()
        for name in ["part", "existing"] {
            await #expect(throws: (any Error).self) {
                try await backend.download("/file", to: tree.url(name), limit: 2, progress: { _ in }, stop: stop)
            }
        }
        #expect(calls.value == 1 && tree.snapshot() == ["existing", "untouched"])
        #expect(try Data(contentsOf: tree.url("existing")) == Data("existing".utf8))
    }

    @Test func replacedPartialAndLinkTargetsSurviveAFailedDownload() async throws {
        let tree = try TestTree("sibling")
        let destination = tree.url("part")
        let backend = try FTPBackend(server: profile(), password: "test") { _, _, _, _, _, _ in
            try FileManager.default.removeItem(at: destination)
            try FileManager.default.createSymbolicLink(at: destination, withDestinationURL: destination.deletingLastPathComponent().appending(path: "sibling"))
            throw POSIXError(.EIO)
        }
        await #expect(throws: (any Error).self) { try await backend.download("/file", to: destination, limit: 5, progress: { _ in }, stop: StopFlag()) }
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: destination.path).hasSuffix("/sibling"))
        #expect(try Data(contentsOf: tree.url("sibling")) == Data("sibling".utf8))
    }

    @Test func listingParsingStopsBetweenLinesAndRejectsAnOversizedLine() throws {
        let listing = Data("type=dir; first\r\ntype=dir; second\r\ntype=dir; third".utf8)
        var lines = 0
        #expect(throws: CancellationError.self) {
            _ = try FTPListing.entries(listing) {
                lines += 1
                return lines == 2
            }
        }
        #expect(lines == 2)
        let prefix = "type=dir;extra=", suffix = "; item"
        let longest = prefix + String(repeating: "a", count: 16_384 - prefix.utf8.count - suffix.utf8.count) + suffix
        #expect(try FTPListing.entries(Data((longest + "\r\n").utf8)).count == 1)
        #expect(throws: CocoaError.self) { try FTPListing.entries(Data((longest + "x\r\n").utf8)) }
    }

    @Test func aListingKeepsBothFTPSpellingsForExactLookups() throws {
        let names = ["Café", "Cafe\u{301}", "\u{301}name"]
        let lines = names.map { "type=file;size=1; " + $0 + "\r\n" }.joined()
        let entries = try FTPListing.entries(Data(lines.utf8))
        #expect(entries.map { Array($0.name.utf8) } == names.map { Array($0.utf8) })
    }

    @Test func profilesAndListingsRejectAmbiguousInput() throws {
        for address in ["ftp://user@host", "ftpes://user:secret@host", "ftpes://user:%ff@host",
                        "ftpes://n%00as", "ftpes://n%40as", "ftpes://host/a/../b", "ftpes://host?q=x", "ftpes://host?%ff",
                        "ftpes://host#%ff", "ftpes://fixture:999999999999999999999999", "ftpes://fixture:65536"] {
            #expect(throws: (any Error).self) { try RemoteServer.ftpProfile(address: address, protection: .explicit, name: "", start: "", editing: nil) }
        }
        for listing in ["type=file;size=1; ../bad\r\n", "type=file;size=-1; abc", "type=file;type=dir;size=0; a",
                        "type=file;size=1; a\ntype=file;size=2; a", "malformed"] {
            #expect(throws: (any Error).self) { try FTPListing.entries(Data(listing.utf8)) }
        }
        #expect(try FTPListing.entries(Data("type=OS.unix=slink:/other; link\n".utf8)).isEmpty)
    }

    @Test func mixedDeletionRefusesServerRootBeforeChangingAnEarlierItem() async throws {
        let ftp = try profile(), sftp = try RemoteServer.sftp(from: "fixture").get()
        let tree = try TestTree(), calls = Counter(), backend = RecordingBackend()
        let copies = RemoteCopyStore(root: tree.root) { id in id == ftp.id ? ftp : id == sftp.id ? sftp : nil }
        let files = RemoteFiles(copies: copies, backends: { _ in calls.add(1); return backend })
        await #expect(throws: (any Error).self) {
            try await files.delete([copies.top(of: sftp.id).appending(path: "safe"), copies.top(of: ftp.id)])
        }
        #expect(calls.value == 0 && backend.changes.isEmpty)
    }
}
