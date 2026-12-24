import Foundation

/// A selection shares its mount preflight and retry budget. Capture every item before any move can replace a later one.
nonisolated struct TrashBatch {
    struct Item {
        let file: ChosenFile.Snapshot
        let mount: URL?
    }

    let items: [Item]
    private var deniedRoots: Set<FilePathKey> = []
    private var remaining: [ChosenFile.Snapshot] = []
    private var reason = FileOps.NoTrash.Reason.unsupported

    init(checking urls: [URL], volume: RemovalVolume.Reader?) throws {
        var parents: [FilePathKey: RemovalVolume] = [:]
        items = try urls.map { url in
            try Task.checkCancellation()
            let disk: RemovalVolume
            if let volume {
                disk = volume(url)
            } else {
                // statfs asks only about the parent. Share its answer among siblings of this operation.
                let key = FilePathKey(url.deletingLastPathComponent().path)
                disk = parents[key] ?? RemovalVolume.read(url)
                parents[key] = disk
            }
            if let refusal = disk.refusal(for: url) { throw refusal }
            guard let file = ChosenFile.Snapshot.capture(url) else { throw FileIdentity.Mismatch() }
            let root: URL? = if case .mounted(let root) = disk { root } else { nil }
            return Item(file: file, mount: root)
        }
    }

    var failure: FileOps.NoTrash? {
        remaining.isEmpty ? nil : FileOps.NoTrash(items: remaining, reason: reason)
    }

    mutating func move(_ item: Item, using native: @Sendable (URL) throws -> URL?) async throws -> URL? {
        try Task.checkCancellation()
        guard item.file.isCurrent else { throw FileIdentity.Mismatch() }
        do {
            return try native(item.file.url)
        } catch {
            return try await recover(item.file, on: item.mount, from: error)
        }
    }

    private mutating func recover(_ original: ChosenFile.Snapshot, on root: URL?, from error: Error) async throws -> URL? {
        try Task.checkCancellation()
        let url = original.url
        let unsupported = (error as? CocoaError).map { FileOps.NoTrash.explains($0, for: url) } == true
        let canTryVolume = root != nil && Trash.unavailable(error)
        guard unsupported || canTryVolume, let item = try? original.reopen() else { throw error }
        if canTryVolume, let root, let result = try await Trash.move(item, on: root, deniedRoots: &deniedRoots) {
            return result
        }
        remaining.append(original)
        if !unsupported { reason = .denied }
        return nil
    }
}
