import Foundation
import StrataModel

/// The job owns one private folder on the destination volume until it publishes a finished result.
nonisolated struct ArchiveStagingDirectory {
    private let folder: ChosenFile
    var url: URL { folder.url }
    var contents: URL { url.appending(path: "contents", directoryHint: .isDirectory) }

    init(for selection: Archiver.Compression, temporaryDirectory: URL) throws {
        try self.init(for: selection.folder, on: selection.destinationDevice, temporaryDirectory: temporaryDirectory,
                      insideInput: selection.includesDirectory)
    }

    init(for selection: Archiver.Extraction, temporaryDirectory: URL) throws {
        try self.init(for: selection.folder, on: selection.destinationDevice, temporaryDirectory: temporaryDirectory,
                      insideInput: { _ in false })
    }

    private init(for destination: URL, on device: dev_t, temporaryDirectory: URL, insideInput: (URL) -> Bool) throws {
        let directory: URL
        let temporary = temporaryDirectory.resolvingSymlinksInPath()
        if FileIdentity.read(temporary.path)?.device == device {
            // Moving files out of a system replacement directory can leave them unreadable (EPERM)
            // after a successful rename, including individual members of an extracted folder.
            guard !insideInput(temporary) else { throw POSIXError(.EPERM) }
            directory = temporary.appending(path: "strata-archive-\(UUID().uuidString)", directoryHint: .isDirectory)
            guard mkdir(directory.path, 0o700) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        } else {
            directory = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                                     appropriateFor: destination, create: true)
        }
        folder = try ChosenFile(directory)
        try verify()
        guard folder.identity.device == device else {
            remove()
            throw POSIXError(.EXDEV)
        }
    }

    func verify() throws {
        try folder.withParent { _, _, info in
            guard info.st_mode & S_IFMT == S_IFDIR else { throw POSIXError(.ENOTDIR) }
        }
    }

    func remove() {
        // A missing or replaced directory no longer belongs to this job.
        try? folder.withParent { parent, name, _ in Archiver.removeTree(name, in: parent) }
    }
}
