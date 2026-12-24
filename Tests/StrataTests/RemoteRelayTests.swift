import Foundation
import Testing
@testable import StrataConnections
@testable import StrataFiles
@testable import StrataModel

struct RemoteRelayTests {
    @Test func aRelayRefusesAChildWithALeadingMarkBeforeOpeningASession() async throws {
        let tree = try TestTree(), server = try RemoteServer.sftp(from: "fixture.invalid").get()
        let copies = RemoteCopyStore(root: tree.root) { _ in server }
        let calls = Counter(), files = RemoteFiles(copies: copies, backends: { _ in calls.add(1); throw RemoteError.unknownServer })
        let source = copies.top(of: server.id).appending(path: "chosen")
        await #expect(throws: POSIXError(.EINVAL)) {
            _ = try await files.relay(source, from: server, into: source.appending(path: "\u{301}child"), expected: server,
                                      replacing: [], stop: StopFlag(), progress: { _ in })
        }
        #expect(calls.value == 0)
    }

    @Test func twoServersCopyAFolderWithoutFetchingTheSourceCache() async throws {
        let local = try TestTree("project/large", "project/nested/a"), target = try TestTree("unrelated"), cache = try TestTree()
        let content = Data(repeating: 0x7d, count: 3 << 20)
        try content.write(to: local.url("project/large"))
        let a = RemoteServer(id: UUID().uuidString, kind: .sftp, name: "Source", host: "source.invalid")
        let b = RemoteServer(id: UUID().uuidString, kind: .sftp, name: "Target", host: "target.invalid")
        let tool = URL(fileURLWithPath: "/usr/libexec/sftp-server")
        let origin = SFTPBackend(client: try SFTPClient(executable: tool, arguments: []))
        let destination = SFTPBackend(client: try SFTPClient(executable: tool, arguments: []))
        defer { origin.close(); destination.close() }
        let copies = RemoteCopyStore(root: cache.root) { $0 == a.id ? a : $0 == b.id ? b : nil }
        let files = RemoteFiles(copies: copies, backends: { $0 == a.id ? origin : destination })
        let source = RemoteCopies.url(forRemotePath: local.url("project").path, top: copies.top(of: a.id))
        let folder = RemoteCopies.url(forRemotePath: target.root.path, top: copies.top(of: b.id))
        let placed = try await files.relay(source, from: a, into: folder, expected: b, replacing: [], stop: StopFlag(), progress: { _ in })
        #expect(placed?.lastPathComponent == "project")
        #expect(try Data(contentsOf: target.url("project/large")) == content)
        #expect(try Data(contentsOf: target.url("project/nested/a")) == Data("project/nested/a".utf8))
        #expect(!FileManager.default.fileExists(atPath: copies.top(of: a.id).path))
        await #expect(throws: (any Error).self) {
            _ = try await files.relay(source, from: a, into: folder, expected: b, replacing: [], stop: StopFlag(), progress: { _ in })
        }
        #expect(try Data(contentsOf: target.url("unrelated")) == Data("unrelated".utf8))
    }

    @Test func shortFailedAndOversizedSourcesCannotPublishACompleteFile() async throws {
        let completedBytes = try RemoteRelayPipe(size: 3)
        try completedBytes.write(Data([1, 2, 3]))
        completedBytes.finish(.failure(POSIXError(.ESTALE)))
        let finalPart = UploadPayload(pipe: completedBytes, size: 3)
        await #expect(throws: (any Error).self) { _ = try await finalPart.read(0, 3) }
        for supplied in [2, 3, 4] {
            let pipe = try RemoteRelayPipe(size: 3)
            let input = UploadPayload(pipe: pipe, size: 3), published = StopFlag()
            await #expect(throws: (any Error).self) {
                try await pipe.transfer {
                    try pipe.write(Data(repeating: 1, count: supplied))
                    if supplied == 3 { throw POSIXError(.ESTALE) }
                } receive: {
                    _ = try await input.read(0, 3)
                    published.set()
                }
            }
            #expect(!published.isSet)
        }
    }

    @Test func destinationFailureWakesABlockedSenderAndClosesTheRelay() async throws {
        let pipe = try RemoteRelayPipe(size: 32 << 20)
        await #expect(throws: (any Error).self) {
            try await pipe.transfer {
                let chunk = Data(repeating: 1, count: 1 << 20)
                try await blocking { for _ in 0..<32 { try pipe.write(chunk) } }
            } receive: {
                throw POSIXError(.ENOSPC)
            }
        }
    }
}
