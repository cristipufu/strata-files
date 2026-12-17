import Foundation
import Synchronization
import Testing
@testable import StrataConnections
@testable import StrataFiles
@testable import StrataModel

nonisolated final class FTPVolume: Sendable {
    enum Node: Equatable { case directory, file(Data), link }
    let contents: Mutex<[String: Node]>
    let overwrites: Bool
    init(overwrites: Bool, entries: [String: Node] = [
        "/": .directory, "/a": .file(Data("old".utf8)), "/ab": .file(Data("other".utf8)),
        "/elsewhere": .directory, "/elsewhere/a": .file(Data("outside".utf8)), "/link": .link,
    ]) {
        self.overwrites = overwrites
        contents = Mutex(entries)
    }

    @MainActor func backend(server: RemoteServer? = nil, beforeWrite: @escaping @Sendable (FTPMutation) throws -> Void = { _ in },
                            beforeList: @escaping @Sendable (String) throws -> Void = { _ in }) throws -> FTPBackend {
        let profile = try server ?? RemoteServer.ftpProfile(address: "user@fixture.invalid", protection: .explicit, name: "Fixture", start: "/", editing: nil)
        return try FTPBackend(server: profile, password: server == nil ? "fixture" : nil, write: { [self] op, _, _, _, tls, request in
            #expect(tls && !request.stopped)
            try beforeWrite(op)
            try contents.withLock { state in
                switch op {
                case .mkdir(let path):
                    guard state[path] == nil else { throw POSIXError(.EEXIST) }
                    state[path] = .directory
                case .store(let path, let input):
                    let size = input?.size ?? 0
                    state[path] = .file(size == 0 ? Data() : try #require(input).read(0, Int(size)))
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
            try beforeList("/" + folder)
            let listing = contents.withLock { state in
                state.compactMap { path, node -> String? in
                    guard path != "/", RemotePath.parent(path) == "/" + folder else { return nil }
                    let facts: String = switch node {
                    case .directory: "type=dir;"
                    case .file(let data): "type=file;size=\(data.count);"
                    case .link: "type=OS.unix=slink;"
                    }
                    return facts + " " + RemotePath.name(path) + "\r\n"
                }.sorted().joined()
            }
            let bytes = Data(listing.utf8)
            if !bytes.isEmpty { try bytes.withUnsafeBytes { guard let buffer = $0.baseAddress, receiver.accept(buffer, count: bytes.count) else { throw POSIXError(.EIO) } } }
        })
    }
}
