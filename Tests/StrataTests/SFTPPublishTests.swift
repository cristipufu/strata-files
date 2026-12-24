import Foundation
import Testing
@testable import StrataConnections
@testable import StrataFiles
@testable import StrataModel

struct SFTPPublishTests {
    let source: TestTree
    let destination: TestTree
    let client: SFTPClient
    let server = RemoteServer(id: UUID().uuidString, kind: .sftp, name: "Publish", host: "fixture.invalid")

    init() throws {
        source = try TestTree("a", "new/nested", "link -> a", ".hidden")
        destination = try TestTree("a", "ab", "elsewhere/a")
        try Data("old".utf8).write(to: destination.url("a"))
        client = try SFTPClient(executable: URL(fileURLWithPath: "/usr/libexec/sftp-server"), arguments: ["-d", destination.root.path])
    }

    private func scan() throws -> SFTPPublish {
        try SFTPPublish.scan(local: source.root, remote: destination.root.path, server: server,
                             hidden: false, client: client, stop: StopFlag())
    }

    @Test(arguments: [false, true])
    func aDifferentSpellingCannotReceiveAPreviewedPublish(duringConnection: Bool) async throws {
        defer { client.close() }
        let cache = try TestTree(), owner = server
        let copies = RemoteCopyStore(root: cache.root) { _ in owner }
        let top = copies.top(of: owner.id), backend = SFTPBackend(client: client)
        try destination.add(["Café/untouched"])
        let root = try client.realPath(destination.url("Café").path)
        let plan = try SFTPPublish.scan(local: source.root, remote: root, server: owner, hidden: false, client: client, stop: StopFlag())
        let composed = root.precomposedStringWithCanonicalMapping
        let replacement = root.utf8.elementsEqual(composed.utf8) ? root.decomposedStringWithCanonicalMapping : composed
        let folder = RemoteCopies.url(forRemotePath: root, top: top)
        copies.spellings.record(.init(), at: duringConnection ? root : replacement, under: top)
        let files = RemoteFiles(copies: copies, backends: { _ in
            copies.spellings.record(.init(), at: replacement, under: top)
            return backend
        })
        let before = destination.snapshot()
        await #expect(throws: CancellationError.self) { try await files.publish(plan, folder: folder, expected: owner) }
        #expect(destination.snapshot() == before)
    }

    @Test func publishOnlyPreviewedFilesAndKeepRemoteOnlyAndLinkedItems() throws {
        defer { client.close() }
        let plan = try scan()
        #expect(plan.entries.map(\.path) == ["a", "ab", "elsewhere", "link", "new", "new/nested"])
        #expect(plan.entries.map(\.action) == [.replace, .keep, .keep, .skip, .createFolder, .upload])
        try plan.apply(client: client, stop: StopFlag())
        #expect(try Data(contentsOf: destination.url("a")) == Data("a".utf8))
        #expect(try Data(contentsOf: destination.url("new/nested")) == Data("new/nested".utf8))
        #expect(try Data(contentsOf: destination.url("ab")) == Data("ab".utf8))
        #expect(try Data(contentsOf: destination.url("elsewhere/a")) == Data("elsewhere/a".utf8))
        #expect(!FileManager.default.fileExists(atPath: destination.url("link").path))
        #expect(try scan().entries.filter { $0.action == .replace || $0.action == .upload }.isEmpty)
    }

    @Test func staleRemoteAndLocalAndCancelledPreviewsMakeNoChanges() throws {
        defer { client.close() }
        let old = try scan()
        try Data("someone else".utf8).write(to: destination.url("a"))
        #expect(throws: (any Error).self) { try old.apply(client: client, stop: StopFlag()) }
        let fresh = try scan()
        try Data("editor changed this".utf8).write(to: source.url("new/nested"))
        #expect(throws: (any Error).self) { try fresh.apply(client: client, stop: StopFlag()) }
        let cancelled = try scan(), stop = StopFlag()
        stop.set()
        #expect(throws: CancellationError.self) { try cancelled.apply(client: client, stop: stop) }
        #expect(try Data(contentsOf: destination.url("a")) == Data("someone else".utf8))
        #expect(!FileManager.default.fileExists(atPath: destination.url("new").path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: destination.root.path).count == 3)
    }

    @Test func newlyOccupiedDestinationRefusesBeforeEarlierReplacements() throws {
        defer { client.close() }
        let plan = try scan()
        try FileManager.default.createSymbolicLink(at: destination.url("new"), withDestinationURL: destination.url("elsewhere"))
        #expect(throws: (any Error).self) { try plan.apply(client: client, stop: StopFlag()) }
        #expect(try Data(contentsOf: destination.url("a")) == Data("old".utf8))
        #expect(!FileManager.default.fileExists(atPath: destination.url("elsewhere/nested").path))
    }
}
