import Foundation
import Testing
@testable import StrataConnections
@testable import StrataFiles
@testable import StrataModel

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
