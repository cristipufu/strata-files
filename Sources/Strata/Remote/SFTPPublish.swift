import CryptoKit
import Foundation

/// A one-way plan bound to the exact local inputs and remote revisions observed in the preview.
package nonisolated struct SFTPPublish: Sendable {
    package enum Action: Sendable { case createFolder, upload, replace, keep, skip }
    package struct Entry: Sendable {
        package let path: String
        package let action: Action
        fileprivate let input: LocalInput?
        fileprivate let previous: SFTPEditDocument.Revision?
    }
    fileprivate struct LocalInput: Sendable {
        let url: URL
        let identity: FileIdentity
        let file: UploadFingerprint?

        init(_ url: URL, _ info: stat) {
            self.url = url
            identity = .from(info)
            file = info.st_mode & S_IFMT == S_IFREG ? UploadFingerprint(info) : nil
        }

        func verify() throws {
            let item = try ChosenFile(url, resolveParent: false)
            try item.withParent { _, _, info in
                guard FileIdentity.from(info) == identity, file.map({ $0 == UploadFingerprint(info) }) != false else { throw POSIXError(.ESTALE) }
            }
        }

        func reader() throws -> FileReadSource {
            let source = try FileReadSource(url, resolveParent: false)
            try verify()
            return source
        }
    }

    let server: RemoteServer
    let root: String
    package let entries: [Entry]

    static func scan(local: URL, remote: String, server: RemoteServer, hidden: Bool, client: SFTPClient, stop: StopFlag) throws -> Self {
        let root = try client.realPath(remote)
        guard root == remote, try client.lstat(root).isDirectory else { throw POSIXError(.ESTALE) }
        guard let real = realpath(local.path, nil) else { throw POSIXError(.ENOENT) }
        let base = URL(fileURLWithPath: String(cString: real), isDirectory: true)
        free(real)
        var pending: [(String, Bool)] = [("", true)]
        var entries: [Entry] = []
        while let (folder, exists) = pending.popLast() {
            try check(stop)
            let localFolder = folder.isEmpty ? base : base.appending(path: folder)
            let chosen = try ChosenFile(localFolder, resolveParent: false)
            let remoteFolder = folder.isEmpty ? root : RemotePath.join(root, folder)
            if exists { try verifyFolder(remoteFolder, client: client) }
            let listed = exists ? try client.list(remoteFolder) : []
            var remoteNames = Set<String>()
            for item in listed {
                guard ContainerCopies.isSafeName(item.name), remoteNames.insert(item.name).inserted else { throw POSIXError(.EINVAL) }
            }
            let localNames = try directoryNames(localFolder)
            let names = Set(localNames).union(remoteNames).filter { (hidden || !$0.hasPrefix(".")) && !$0.hasPrefix(".strata-edit-") }
            guard names.count <= 25_000 - entries.count else { throw CocoaError(.fileReadTooLarge) }
            for name in names.sorted() {
                try check(stop)
                guard ContainerCopies.isSafeName(name) else { throw POSIXError(.EINVAL) }
                let relative = folder.isEmpty ? name : RemotePath.join(folder, name)
                let path = RemotePath.join(root, relative)
                let url = localFolder.appending(path: name)
                let present = remoteNames.contains(name)
                var info = stat()
                var action = Action.keep
                var input: LocalInput?, previous: SFTPEditDocument.Revision?
                if lstat(url.path, &info) == 0 {
                    switch info.st_mode & S_IFMT {
                    case S_IFDIR:
                        if try !present || client.lstat(path).isDirectory {
                            input = LocalInput(url, info)
                            action = present ? .keep : .createFolder
                            pending.append((relative, present))
                        } else { action = .skip }
                    case S_IFREG:
                        if try !present || client.lstat(path).isRegularFile {
                            let candidate = LocalInput(url, info)
                            input = candidate
                            if present {
                                let revision = try SFTPEditDocument.version(path, client: client, stop: stop)
                                previous = revision
                                action = try digest(candidate.reader(), stop: stop) == revision.digest ? .keep : .replace
                            } else { action = .upload }
                        } else { action = .skip }
                    default: action = .skip
                    }
                } else if errno != ENOENT || !present { throw POSIXError(.ESTALE) }
                entries.append(Entry(path: relative, action: action, input: input, previous: previous))
            }
            try chosen.withParent { _, _, info in
                guard info.st_mode & S_IFMT == S_IFDIR else { throw POSIXError(.ESTALE) }
            }
        }
        // Parents always precede their children when applying the plan.
        return Self(server: server, root: root, entries: entries.sorted { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) })
    }

    private static func directoryNames(_ url: URL) throws -> [String] {
        let directory = try ChosenFile.openDirectory(url.path)
        defer { close(directory) }
        return try ChosenFile.names(in: directory)
    }

    private static func check(_ stop: StopFlag) throws {
        if stop.isSet { throw CancellationError() }
    }

    private static func verifyFolder(_ path: String, client: SFTPClient) throws {
        guard try client.realPath(path) == path, try client.lstat(path).isDirectory else { throw POSIXError(.ESTALE) }
    }

    private static func digest(_ source: FileReadSource, stop: StopFlag) throws -> Data {
        let file = try source.open()
        defer { try? file.close() }
        var hash = SHA256()
        while let bytes = try FileRead.chunk(file, upToCount: 128 << 10), !bytes.isEmpty {
            try check(stop)
            hash.update(data: bytes)
        }
        try source.verify(file)
        return Data(hash.finalize())
    }

    func apply(client: SFTPClient, stop: StopFlag) throws {
        // Check the whole preview before making its first change, then recheck each claim at publication.
        for entry in entries {
            try Self.check(stop)

            if entry.action == .keep || entry.action == .skip { continue }
            try entry.input?.verify()
            let path = RemotePath.join(root, entry.path)
            if let previous = entry.previous {
                guard try SFTPEditDocument.version(path, client: client, stop: stop) == previous else { throw POSIXError(.ESTALE) }
            } else {
                do { _ = try client.lstat(path); throw RemoteError.exists(entry.path) }
                catch SFTPError.status(SFTPError.noSuchFile, _) {}
            }
        }
        for entry in entries where entry.action != .keep && entry.action != .skip {
            try Self.check(stop)
            let path = RemotePath.join(root, entry.path)
            try Self.verifyFolder(RemotePath.parent(path), client: client)
            guard let input = entry.input else { throw POSIXError(.ESTALE) }
            try input.verify()
            if entry.action == .createFolder {
                try client.makeFolder(path)
            } else {
                try Self.publish(input.reader(), to: path, expected: entry.previous, client: client, stop: stop)
            }
        }
    }

    private static func publish(_ source: FileReadSource, to path: String, expected: SFTPEditDocument.Revision?, client: SFTPClient, stop: StopFlag) throws {
        let file = try source.open()
        defer { try? file.close() }
        try install(file, to: path, expected: expected, client: client, stop: stop, progress: { _ in }) { try source.verify(file) }
    }

    static func install(_ file: FileHandle, to path: String, expected: SFTPEditDocument.Revision?, client: SFTPClient, stop: StopFlag,
                        progress: (Int64) -> Void, verify: () throws -> Void) throws {
        let transaction = SFTPEditTransaction(original: path, client: client)
        let permissions = expected?.permissions ?? 0o644
        guard permissions & 0o7000 == 0 else { throw POSIXError(.EPERM) }
        try transaction.prepare()
        do {
            try client.upload(file, to: transaction.staged, permissions: permissions & 0o777, exclusive: true, progress: progress, stop: { stop.isSet })
            try verify()
            try verifyFolder(RemotePath.parent(path), client: client)
            try check(stop)
            if let expected {
                let staged = try client.lstat(transaction.staged)
                guard staged.uid == expected.owner, staged.gid == expected.group else { throw POSIXError(.EPERM) }
                try transaction.install {
                    guard try SFTPEditDocument.version(transaction.previous, client: client, stop: stop) == expected else { throw POSIXError(.ESTALE) }
                    try verify()
                    try check(stop)
                }
            } else {
                try client.rename(transaction.staged, to: path)
                try? client.removeFolder(RemotePath.parent(transaction.staged))
            }
        } catch {
            throw SFTPEditRecovery(previous: transaction.previous, staged: transaction.staged, cause: error)
        }
    }
}
