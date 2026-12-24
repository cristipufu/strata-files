import Foundation
import StrataSupport

extension FileEntry {
    /// An icon's item count must never fetch a folder, follow a replacement or publish a partial listing.
    package func localChildCount(showHidden: Bool) async -> Int? {
        guard isFolder, !isSymlink, !isVolume else { return nil }
        return await OwnThread.runUnlessCancelled(checking: { cancelled in
            try? DatalessFile.withoutMaterializing {
                guard DatalessFile.materializesNothing, !cancelled() else { return nil }
                let folder = try ChosenFile(url, resolveParent: false)
                guard matchesForReading(folder.identity) else { return nil }
                let count = try folder.countChildren(showHidden: showHidden, cancelled: cancelled)
                return try folder.withParent { _, _, info in
                    cancelled() || DatalessFile.isDataless(info) ? nil : count
                }
            }
        }) ?? nil
    }
}

private extension ChosenFile {
    nonisolated func countChildren(showHidden: Bool, cancelled: () -> Bool) throws -> Int {
        try withParent { parent, name, info in
            guard info.st_mode & S_IFMT == S_IFDIR, !DatalessFile.isDataless(info) else { throw POSIXError(.EINVAL) }
            let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            defer { close(fd) }
            var opened = stat()
            guard fstat(fd, &opened) == 0, FileIdentity.from(opened) == identity,
                  !DatalessFile.isDataless(opened) else { throw POSIXError(.ESTALE) }
            var count = 0
            try ChosenFile.forEachName(in: fd) { name in
                guard !cancelled() else { throw CancellationError() }
                if showHidden || !name.hasPrefix(".") { count += 1 }
            }
            return count
        }
    }
}
