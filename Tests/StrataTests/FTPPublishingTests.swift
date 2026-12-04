import Foundation
import Synchronization
import Testing
@testable import StrataConnections
@testable import StrataFiles
@testable import StrataModel

private nonisolated final class FTPVolume: Sendable {
    enum Node: Equatable { case directory, file(Data), link }
    let contents = Mutex<[String: Node]>(["/": .directory, "/a": .file(Data("old".utf8)), "/ab": .file(Data("other".utf8)),
                                         "/elsewhere": .directory, "/elsewhere/a": .file(Data("outside".utf8)), "/link": .link])
    let overwrites: Bool
    init(overwrites: Bool) { self.overwrites = overwrites }

    @MainActor func backend() throws -> FTPBackend {
        let profile = try RemoteServer.ftpProfile(address: "user@fixture.invalid", protection: .explicit, name: "Fixture", start: "/", editing: nil)
        return try FTPBackend(server: profile, password: "fixture", write: { [self] op, _, _, _, tls, request in
            #expect(tls && !request.stopped)
            try contents.withLock { state in
                switch op {
                case .mkdir(let path):
                    guard state[path] == nil else { throw POSIXError(.EEXIST) }
                    state[path] = .directory
                case .store(let path, let input):
                    let size = input?.fingerprint.size ?? 0
                    state[path] = .file(size == 0 ? Data() : try #require(input).read(offset: 0, length: Int(size)))
                case .rename(let a, let b):
                    guard let node = state[a] else { throw POSIXError(.ENOENT) }
                    if state[b] != nil && !overwrites { throw FTPReplyError(code: 550, detail: "Occupied") }
                    state[a] = nil; state[b] = node
                case .delete(let path):
                    guard case .file = state[path] else { throw POSIXError(.EPERM) }
                    state[path] = nil
                case .rmdir(let path):
                    guard state[path] == .directory, !state.keys.contains(where: { $0.hasPrefix(path + "/") }) else { throw POSIXError(.ENOTEMPTY) }
                    state[path] = nil
                }
            }
        }, read: { [self] url, _, _, _, list, receiver in
            guard list else { throw POSIXError(.EINVAL) }
            let folder = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let listing = contents.withLock { state in
                state.compactMap { path, node -> String? in
                    guard path != "/", RemotePath.parent(path) == "/" + folder else { return nil }
                    let facts: String = switch node {
                    case .directory: "type=dir;"
                    case .file(let data): "type=file;size=\(data.count);"
                    case .link: "type=OS.unix=slink;"
                    }
                    return facts + " " + RemotePath.name(path) + "\r\n"
                }.joined()
            }
            let bytes = Data(listing.utf8)
            if !bytes.isEmpty { try bytes.withUnsafeBytes { guard let buffer = $0.baseAddress, receiver.accept(buffer, count: bytes.count) else { throw POSIXError(.EIO) } } }
        })
    }
}

struct FTPPublishingTests {
    @Test func publishRenameAndDeleteOnlyTheIntendedNames() async throws {
        let volume = FTPVolume(overwrites: false), backend = try volume.backend()
        let tree = try TestTree("fresh")
        try await backend.makeFolder("/folder")
        try await backend.upload(tree.url("fresh"), to: "/folder/upload", modified: nil, progress: { _ in }, stop: StopFlag())
        try await backend.rename("/folder/upload", to: "/folder/renamed")
        await #expect(throws: (any Error).self) { try await backend.rename("/folder/renamed", to: "/ab") }
        await #expect(throws: (any Error).self) { try await backend.upload(tree.url("fresh"), to: "/a", modified: nil, progress: { _ in }, stop: StopFlag()) }
        try await backend.publish(tree.url("fresh"), to: "/a", mayReplace: true, stop: StopFlag(), progress: { _ in })
        try await backend.remove("/folder")
        await #expect(throws: (any Error).self) { try await backend.remove("/link") }
        await #expect(throws: (any Error).self) { try await backend.remove("/link/a") }
        let state = volume.contents.withLock { $0 }
        #expect(state["/a"] == .file(Data("fresh".utf8)) && state["/ab"] == .file(Data("other".utf8)))
        #expect(state["/elsewhere/a"] == .file(Data("outside".utf8)) && state["/link"] == .link && state["/folder"] == nil)
        #expect(state.contains { $0.key.hasSuffix("/original") && $0.value == .file(Data("old".utf8)) })
    }

    @Test func permissiveRenameUnsafePathsAndRootLeaveTheServerUntouched() async throws {
        let volume = FTPVolume(overwrites: true), backend = try volume.backend(), tree = try TestTree("file")
        let initial = volume.contents.withLock { $0 }
        for path in ["/", "/../out", "/link/child", "/hello\r\nDELE /a"] {
            await #expect(throws: (any Error).self) { try await backend.makeFolder(path) }
        }
        await #expect(throws: (any Error).self) { try await backend.rename("/a", to: "/b") }
        await #expect(throws: (any Error).self) { try await backend.publish(tree.url("file"), to: "/a", mayReplace: true, stop: StopFlag(), progress: { _ in }) }
        #expect(volume.contents.withLock { $0 } == initial)
    }
}
