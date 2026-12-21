import Foundation

/// A provider can accept an item only while it is still the one the user selected.
package nonisolated enum CloudAction: Sendable {
    case download, removeDownload

    package struct Target: Sendable {
        fileprivate let action: CloudAction
        fileprivate let entry: FileEntry
        fileprivate let usesFileProvider: Bool
        package var url: URL { entry.url }
    }

    package func target(_ entry: FileEntry, status: CloudStatus?) -> Target? {
        guard CloudFolders.isLocalFile(entry.url), entry.fileNumber != nil, !entry.isVolume, !entry.isSymlink,
              entry.isRegular || entry.isDirectory, let status else { return nil }
        switch self {
        case .download:
            guard status.canDownload, status != .providerOnly || entry.isRegular else { return nil }
        case .removeDownload:
            guard status.isRemovable, entry.isRegular else { return nil }
        }
        return Target(action: self, entry: entry, usesFileProvider: status == .providerOnly)
    }

    package typealias Failure = (url: URL, error: any Error)

    package func perform(_ targets: [Target], home: URL) async -> [Failure] {
        await OwnThread.runUnlessCancelled { cancelled in
            run(targets, cancelled: cancelled, status: { CloudStatus.read($0, home: home) })
        } ?? []
    }

    /// The provider owns directory downloads. Never resolve a child through a name that could have changed since
    /// the request for its parent, even if the provider refuses the parent.
    func run(_ targets: [Target], cancelled: () -> Bool = { false }, status: (URL) -> CloudStatus?,
             download: (URL) throws -> Void = { try FileManager.default.startDownloadingUbiquitousItem(at: $0) },
             evict: (URL) throws -> Void = { try FileManager.default.evictUbiquitousItem(at: $0) }) -> [Failure] {
        let selection = outermost(targets)
        var prepared: [Prepared] = []
        var refused: [FilePathKey: Error] = [:]
        for target in selection {
            guard !cancelled() else { return [] }
            do {
                let chosen = try choose(target)
                prepared.append(Prepared(target: target, file: chosen.snapshot))
            } catch { refused[FilePathKey(target.url)] = error }
        }
        // Check a batch before the first change. Recheck each item again when its turn arrives, since a
        // previous request can change another file or its provider state.
        if refused.isEmpty, prepared.count > 1 {
            for item in prepared {
                guard !cancelled() else { return [] }
                do { _ = try verifiedFile(item, status: status) }
                catch { refused[FilePathKey(item.target.url)] = error }
            }
        }
        if !refused.isEmpty {
            return selection.map { ($0.url, refused[FilePathKey($0.url)] ?? FileIdentity.Mismatch()) }
        }
        return submit(prepared, cancelled: cancelled, status: status, download: download, evict: evict)
    }

    private struct Prepared {
        let target: Target
        let file: ChosenFile.Snapshot
    }

    private func outermost(_ targets: [Target]) -> [Target] {
        let selection = Dictionary(targets.map { (FilePathKey($0.entry.locationKey), $0) }, uniquingKeysWith: { first, _ in first })
        let urls = FileOps.outermost(targets.map(\.url))
        return urls.compactMap { selection[FilePathKey($0)] }
    }

    private func submit(_ prepared: [Prepared], cancelled: () -> Bool, status: (URL) -> CloudStatus?,
                        download: (URL) throws -> Void, evict: (URL) throws -> Void) -> [Failure] {
        var failures: [Failure] = []
        for item in prepared {
            guard !cancelled() else { break }
            let target = item.target
            do {
                let chosen = try verifiedFile(item, status: status)
                guard !cancelled() else { break }
                switch self {
                case .removeDownload: try evict(chosen.url)
                case .download where target.usesFileProvider: try Self.coordinate(chosen)
                case .download: try download(chosen.url)
                }
            } catch { failures.append((target.url, error)) }
        }
        return failures
    }

    /// The status lookup can block or replace the item. Check both sides of it without holding the leaf open
    /// during eviction, which some providers refuse.
    private func verifiedFile(_ item: Prepared, status: (URL) -> CloudStatus?) throws -> ChosenFile {
        let target = item.target
        let chosen = try item.file.reopen()
        try chosen.withParent { _, _, info in
            guard info.st_mode & S_IFMT == (target.entry.isDirectory ? S_IFDIR : S_IFREG) else { throw POSIXError(.ESTALE) }
        }
        guard let current = self.target(target.entry, status: status(target.url)),
              current.usesFileProvider == target.usesFileProvider else { throw POSIXError(.EPERM) }
        try chosen.withParent { _, _, _ in }
        return chosen
    }

    private func choose(_ target: Target) throws -> ChosenFile {
        guard target.action == self else { throw POSIXError(.EINVAL) }
        let chosen = try ChosenFile(target.url, resolveParent: false)
        guard chosen.identity.matchesListing(number: target.entry.fileNumber, created: target.entry.created) else {
            throw POSIXError(.ESTALE)
        }
        return chosen
    }

    /// File coordination asks the installed provider to materialize the file before handing it to a reader.
    private static func coordinate(_ chosen: ChosenFile) throws {
        let coordinator = NSFileCoordinator()
        var coordinationError: NSError?
        var readError: (any Error)?
        var accessed = false
        coordinator.coordinate(readingItemAt: chosen.url, options: [], error: &coordinationError) { visible in
            accessed = true
            do {
                guard FilePathKey(visible) == FilePathKey(chosen.url) else { throw POSIXError(.ESTALE) }
                try chosen.withDescriptor { _, info in
                    guard !DatalessFile.isDataless(info) else { throw POSIXError(.EAGAIN) }
                }
            } catch { readError = error }
        }
        if let error = coordinationError { throw error }
        if let error = readError { throw error }
        guard accessed else { throw POSIXError(.EIO) }
    }
}
