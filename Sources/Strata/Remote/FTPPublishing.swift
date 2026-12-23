import Foundation

nonisolated extension FTPBackend: RemotePublisher {
    func checkedItem(_ path: String) async throws -> ListedEntry? {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.first == "", parts.count >= 2, RemoteServer.isValidPath(path),
              parts.dropFirst().allSatisfy({ ContainerCopies.isSafeName(String($0)) }) else { throw POSIXError(.EINVAL) }
        var parent = "/"
        for (index, component) in parts.dropFirst().enumerated() {
            let item = try await entries(parent, forMutation: true).first { $0.name == component }
            if index == parts.count - 2 { return item }
            guard item?.kind == .directory else { throw POSIXError(.ENOTDIR) }
            parent = RemotePath.join(parent, String(component))
        }
        throw POSIXError(.EINVAL)
    }

    private func scratch(in folder: String) async throws -> String {
        let name = RemotePath.join(folder, ".strata-ftp-" + UUID().uuidString)
        try await performMutation(.mkdir(name))
        guard try await checkedItem(name)?.kind == .directory else { throw POSIXError(.ESTALE) }
        return name
    }

    /// RNTO has no standardized exclusive flag. Test the server's actual collision policy with two owned
    /// entries of the same kind before using it to publish anything in this directory.
    private func requireExclusiveRename(in scratch: String, directory: Bool) async throws {
        let first = RemotePath.join(scratch, "probe-a"), second = RemotePath.join(scratch, "probe-b")
        let create: @Sendable (String) -> FTPMutation = { directory ? .mkdir($0) : .store($0, nil) }
        let remove: @Sendable (String) -> FTPMutation = { directory ? .rmdir($0) : .delete($0) }
        try await performMutation(create(first))
        try await performMutation(create(second))
        do {
            try await performMutation(.rename(first, second))
        } catch let error as FTPReplyError where [550, 553].contains(error.code) {
            let type: ListedEntry.Kind = directory ? .directory : .file
            guard try await checkedItem(first)?.kind == type, try await checkedItem(second)?.kind == type else { throw POSIXError(.ESTALE) }
            try await performMutation(remove(first))
            try await performMutation(remove(second))
            return
        }
        try await performMutation(remove(second))
        throw RemoteError.refused(String(localized: "This FTP server allows renaming over existing items. Use SFTP to publish safely."))
    }

    func makeFolder(_ path: String) async throws {
        guard try await checkedItem(path) == nil else { throw RemoteError.exists(RemotePath.name(path)) }
        try await performMutation(.mkdir(path))
    }

    func rename(_ path: String, to newPath: String) async throws {
        guard path != newPath, !newPath.hasPrefix(path + "/"), let item = try await checkedItem(path),
              [.file, .directory].contains(item.kind) else { throw POSIXError(.EINVAL) }
        guard try await checkedItem(newPath) == nil else { throw RemoteError.exists(RemotePath.name(newPath)) }
        let work = try await scratch(in: RemotePath.parent(newPath))
        do {
            try await requireExclusiveRename(in: work, directory: item.kind == .directory)
            guard try await checkedItem(path) == item, try await checkedItem(newPath) == nil else { throw POSIXError(.ESTALE) }
            try await performMutation(.rename(path, newPath))
        } catch {
            try? await performMutation(.rmdir(work))
            throw error
        }
        try? await performMutation(.rmdir(work))
    }

    func upload(_ source: URL, to path: String, modified: Date?, progress: @escaping @Sendable (Int64) -> Void, stop: StopFlag) async throws {
        try await publish(source, to: path, mayReplace: false, stop: stop, progress: progress)
    }

    func publish(_ url: URL, to path: String, modified: Date? = nil, mayReplace: Bool, stop: StopFlag, progress: @escaping @Sendable (Int64) -> Void) async throws {
        try await publish(FTPUploadInput(UploadSource(url)), to: path, mayReplace: mayReplace, stop: stop, progress: progress)
    }

    func receive(_ path: String, through pipe: RemoteRelayPipe, mayReplace: Bool, stop: StopFlag, progress: @escaping @Sendable (Int64) -> Void) async throws {
        try await publish(FTPUploadInput(pipe), to: path, mayReplace: mayReplace, stop: stop, progress: progress)
    }

    private func publish(_ file: FTPUploadInput, to path: String, mayReplace: Bool, stop: StopFlag, progress: @escaping @Sendable (Int64) -> Void) async throws {
        let original = try await checkedItem(path)
        guard original == nil || (mayReplace && original?.kind == .file) else { throw RemoteError.exists(RemotePath.name(path)) }
        let work = try await scratch(in: RemotePath.parent(path))
        let staged = RemotePath.join(work, "upload"), previous = RemotePath.join(work, "original")
        do {
            try await requireExclusiveRename(in: work, directory: false)
            try await performMutation(.store(staged, file), stop: stop, progress: progress)
            try await blocking { try file.verify() }
            guard !stop.isSet else { throw CancellationError() }
            guard try await checkedItem(staged)?.size == file.size, try await checkedItem(path) == original else { throw POSIXError(.ESTALE) }
            if let original {
                try await performMutation(.rename(path, previous))
                do {
                    let claim = try await checkedItem(previous)
                    guard claim?.kind == .file, claim?.size == original.size, claim?.modified == original.modified else { throw POSIXError(.ESTALE) }
                    try await performMutation(.rename(staged, path))
                } catch {
                    do { try await performMutation(.rename(previous, path)) }
                    catch { throw SFTPEditRecovery(previous: previous, staged: staged, cause: error) }
                    throw error
                }
                // The old file is still recoverable even if a writer had it open when it moved.
            } else {
                try await performMutation(.rename(staged, path))
                try? await performMutation(.rmdir(work))
            }
        } catch {
            // RMD removes only an empty directory. Preserve partial data or an ambiguous rename for recovery.
            try? await performMutation(.rmdir(work))
            throw SFTPEditRecovery(previous: previous, staged: staged, cause: error)
        }
    }

    func remove(_ path: String, progress: RemoteChangeProgress) async throws {
        try progress.checkCancellation()
        guard let root = try await checkedItem(path) else { throw POSIXError(.ENOENT) }
        var pending = [(path, root)], planned: [(String, ListedEntry)] = []
        while let (name, entry) = pending.popLast() {
            try progress.checkCancellation()
            guard planned.count < 25_000, [.file, .directory].contains(entry.kind) else { throw POSIXError(.EPERM) }
            planned.append((name, entry))
            if entry.kind == .directory {
                guard try await checkedItem(name)?.kind == .directory else { throw POSIXError(.ESTALE) }
                for child in try await entries(name, forMutation: true) { pending.append((RemotePath.join(name, child.name), child)) }
            }
        }
        progress.changing(count: planned.count)
        for (name, entry) in planned.reversed() {
            try progress.checkCancellation()
            let current = try await checkedItem(name)
            guard current?.kind == entry.kind, entry.kind == .directory || current == entry else { throw POSIXError(.ESTALE) }
            try progress.checkCancellation()
            try await performMutation(entry.kind == .directory ? .rmdir(name) : .delete(name))
            progress.confirmed()
        }
    }
}
