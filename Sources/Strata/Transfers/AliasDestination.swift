import Foundation
import StrataModel
import StrataSupport

/// A destination can be a folder link. Pin the folder it named before planning and check
/// both that link and the staging directory again before publishing each alias.
nonisolated struct AliasDestination {
    private let folder: URL
    let resolved: URL
    private let directory: OpenDirectory

    init(_ folder: URL, copies: CopyProviders, expected: FileIdentity?) throws {
        guard folder.isFileURL, !folder.path.utf8.contains(0) else { throw CocoaError(.fileWriteInvalidFileName) }
        let path = RealPath.of(folder.path)
        let resolved = URL(filePath: path, directoryHint: .isDirectory)
        guard !ReadOnlyCopies.contains(folder, copies: copies), !ReadOnlyCopies.contains(resolved, copies: copies) else {
            throw FileOps.insideArchiveError
        }
        guard !Trash.isTrash(resolved), !Trash.isInTrash(resolved) else { throw CocoaError(.fileWriteNoPermission) }
        self.folder = folder
        self.resolved = resolved
        directory = try OpenDirectory(taking: ChosenFile.openDirectory(path))
        if let expected, directory.original != expected { throw FileIdentity.Mismatch() }
    }

    private func verify() throws {
        guard RealPath.of(folder.path).utf8.elementsEqual(resolved.path.utf8) else { throw FileIdentity.Mismatch() }
        let current = try ChosenFile.openDirectory(resolved.path)
        defer { close(current) }
        try directory.verify(reopened: current)
    }

    func withStagingFolder<T>(_ body: (Staging) throws -> T) throws -> T {
        try Task.checkCancellation()
        try verify()
        return try directory.withDescriptor { parent in
            let name = ".strata-" + UUID().uuidString
            guard mkdirat(parent, name, 0o700) == 0 else { throw Self.error() }
            let opened = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard opened >= 0 else { throw Self.error() }
            let scratch = try OpenDirectory(taking: opened)
            defer { scratch.withDescriptor { ChosenFile.removeCreatedEntry($0, named: name, in: parent) } }
            return try body(Staging(destination: self, name: name, scratch: scratch))
        }
    }

    struct Staging {
        fileprivate let destination: AliasDestination
        fileprivate let name: String
        fileprivate let scratch: OpenDirectory

        private let staged = "alias"

        func place(_ bookmark: Data, as proposed: String, keepingExtension: Bool) throws -> AliasMaker.Made {
            guard DirectoryEntryName.isChild(proposed) else { throw CocoaError(.fileWriteInvalidFileName) }
            return try destination.directory.withDescriptor { parent in
                try verify(in: parent)
                return try withBookmark(bookmark) { staging, identity in
                    try verify(in: parent)
                    try Task.checkCancellation()
                    return try ExclusiveRename.claim(proposed, keepingExtension: keepingExtension) { candidate in
                        try ExclusiveRename.move(staged, in: staging, to: candidate, in: parent, expected: identity)
                        let url = destination.resolved.appending(path: candidate, directoryHint: .notDirectory)
                        return AliasMaker.Made(url: url, identity: identity)
                    }
                }
            }
        }

        private func verify(in parent: Int32) throws {
            try destination.verify()
            try scratch.verify(in: parent, named: name)
        }

        private func withBookmark<T>(_ bookmark: Data, install: (Int32, FileIdentity) throws -> T) throws -> T {
            try scratch.withDescriptor { staging in
                let output = openat(staging, staged, O_CREAT | O_EXCL | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o666)
                guard output >= 0 else { throw AliasDestination.error() }
                defer { close(output) }
                do {
                    // Foundation overwrites its URL. On macOS opening /dev/fd/N duplicates N, so a
                    // name replaced during the write can neither receive the bookmark nor be removed.
                    let file = URL(filePath: "/dev/fd/\(output)", directoryHint: .notDirectory)
                    try URL.writeBookmarkData(bookmark, to: file)
                    return try install(staging, FileIdentity.read(descriptor: output))
                } catch {
                    ChosenFile.removeCreatedEntry(output, named: staged, in: staging)
                    throw error
                }
            }
        }
    }

    private static func error() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}
