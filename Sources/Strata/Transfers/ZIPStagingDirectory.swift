import Foundation
import StrataModel

/// Owns the private directory for one ZIP, on the disk where the completed archive will be renamed into place.
nonisolated struct ZIPStagingDirectory {
    private let folder: ChosenFile
    var url: URL { folder.url }

    init(for selection: Archiver.Compression, temporaryDirectory: URL) throws {
        let directory: URL
        let temporary = temporaryDirectory.resolvingSymlinksInPath()
        if FileIdentity.read(temporary.path)?.device == selection.destinationDevice {
            // Moving a ZIP out of a system item-replacement directory can leave it unreadable (EPERM)
            // even after a successful rename. Use our own private directory on the same volume.
            guard !selection.includesDirectory(temporary) else { throw POSIXError(.EPERM) }
            directory = temporary.appending(path: "strata-zip-\(UUID().uuidString)", directoryHint: .isDirectory)
            guard mkdir(directory.path, 0o700) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        } else {
            directory = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                                     appropriateFor: selection.folder, create: true)
        }
        folder = try ChosenFile(directory)
        try verify()
        guard folder.identity.device == selection.destinationDevice else {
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
