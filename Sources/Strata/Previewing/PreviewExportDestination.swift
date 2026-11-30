import Foundation
import StrataModel

/// The selected folder stays pinned while the edit is rendered. Only a complete, newly named sibling can be published.
nonisolated final class PreviewExportDestination: Sendable {
    struct Receipt: Sendable {
        let url: URL
        let identity: FileIdentity
    }

    private let folder: ChosenFile
    private let directory: Int32
    private let stem: String
    private let fileExtension: String

    init(folder url: URL, name: String, extension fileExtension: String, copies: CopyProviders) throws {
        guard url.isFileURL, Self.permits(url, copies: copies),
              Self.permits(url.resolvingSymlinksInPath(), copies: copies),
              !name.isEmpty, !name.contains("/"), !name.contains("\0"),
              !fileExtension.isEmpty, fileExtension.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) })
        else { throw CocoaError(.fileWriteInvalidFileName) }
        let folder = try ChosenFile(url)
        let fd = try folder.withParent { parent, name, info in
            guard info.st_mode & S_IFMT == S_IFDIR else { throw POSIXError(.ENOTDIR) }
            let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw Self.ioError() }
            var opened = stat()
            guard fstat(fd, &opened) == 0, FileIdentity.from(opened) == folder.identity else {
                close(fd)
                throw POSIXError(.ESTALE)
            }
            return fd
        }
        directory = fd
        self.folder = folder
        self.fileExtension = fileExtension
        stem = (name as NSString).deletingPathExtension
    }

    deinit { close(directory) }

    private static func permits(_ url: URL, copies: CopyProviders) -> Bool {
        let path = url.lexicallyStandardized.path, preview = copies.previewRoot.lexicallyStandardized.path
        return path != preview && !path.hasPrefix(preview + "/") && !ReadOnlyCopies.contains(url, copies: copies)
    }

    func publish(from source: FileReadSource, bytes: Data) async throws -> Receipt {
        try await publish(from: source) { output in
            let chunkSize = 1 << 20
            var start = bytes.startIndex
            while start < bytes.endIndex {
                try Task.checkCancellation()
                let end = bytes.index(start, offsetBy: chunkSize, limitedBy: bytes.endIndex) ?? bytes.endIndex
                try output.write(contentsOf: bytes[start..<end])
                start = end
            }
        }
    }

    @concurrent func publish(from source: FileReadSource, write: @escaping @Sendable (FileHandle) throws -> Void) async throws -> Receipt {
        try Task.checkCancellation()
        let input = try source.open()
        defer { try? input.close() }
        let quarantine = try PreviewQuarantine.read(input.fileDescriptor)
        try folder.withParent { _, _, _ in }
        let temporary = ".strata-" + UUID().uuidString
        let fd = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Self.ioError() }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw Self.ioError() }
        let identity = FileIdentity.from(info)
        defer {
            if owns(temporary, identity) { _ = unlinkat(directory, temporary, 0) }
        }
        try write(handle)
        guard fstat(fd, &info) == 0, info.st_size > 0 else { throw CocoaError(.fileWriteUnknown) }
        try PreviewQuarantine.apply(fd, quarantine: quarantine)
        try handle.synchronize()
        for index in 1...10_000 {
            try Task.checkCancellation()
            try source.verify(input)
            try folder.withParent { _, _, _ in }
            guard owns(temporary, identity) else { throw POSIXError(.ESTALE) }
            let suffix = index == 1 ? FileOps.nameText(String(localized: " copy"), english: " copy")
                : FileOps.nameText(String(localized: " copy \(String(index))"), english: " copy \(index)")
            let leaf = FileOps.name(stem + "." + fileExtension, adding: suffix, keepingExtension: true)
            if renameatx_np(directory, temporary, directory, leaf, UInt32(RENAME_EXCL)) == 0 {
                return Receipt(url: folder.url.appendingPathComponent(leaf), identity: identity)
            }
            if errno != EEXIST { throw Self.ioError() }
        }
        throw CocoaError(.fileWriteFileExists)
    }

    private func owns(_ name: String, _ expected: FileIdentity) -> Bool {
        var info = stat()
        return fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 && FileIdentity.from(info) == expected
    }

    private static func ioError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}
