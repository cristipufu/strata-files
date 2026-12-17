import CZIPWriter
import Foundation
import StrataArchiveClient
import StrataArchives
import StrataModel
import StrataSupport

/// All jobs from one sheet share a single, wipeable copy. Reject anything Extract couldn't pass to its worker.
package nonisolated final class ZIPPassword: Sendable {
    fileprivate let secret: ArchiveService.Secret

    package init?(_ text: String) throws {
        guard !text.isEmpty else { return nil }
        try ArchiveReader.validate(password: text)
        secret = ArchiveService.Secret(nullTerminated: text)
    }
}

/// Only file data is encrypted in a WinZip AES archive. Names, folders and symbolic links remain visible.
/// Use the system writer directly so the password never appears in a command line or environment.
nonisolated struct EncryptedZIP {
    private static let chunkSize = 256 << 10
    private let writer: OpaquePointer
    private let control: Archiver.Control
    private let read: FileRead.Reader
    private var hasContents = false

    static func write(_ selection: Archiver.Compression, to zip: URL, password: ZIPPassword, control: Archiver.Control,
                      read: @escaping FileRead.Reader) throws {
        // libarchive uses the calling thread's character set to decide whether to mark ZIP names as UTF-8.
        guard let utf8 = newlocale(LC_CTYPE_MASK, "en_US.UTF-8", nil) else { throw POSIXError(.EINVAL) }
        defer { freelocale(utf8) }
        guard let previous = uselocale(utf8) else { throw POSIXError(.EINVAL) }
        defer { uselocale(previous) }

        let output = open(zip.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let file = FileHandle(fileDescriptor: output, closeOnDealloc: true)
        guard let writer = archive_write_new() else { throw POSIXError(.ENOMEM) }
        defer { archive_write_free(writer) }
        var archive = EncryptedZIP(writer: writer, control: control, read: read)
        do {
            try archive.start(output, password: password)
            try archive.add(selection)
            try archive.finish()
        } catch {
            // Don't let archive_write_free finish a cancelled or incomplete file.
            archive_write_fail(writer)
            throw error
        }
        try file.close()
    }

    private func start(_ output: Int32, password: ZIPPassword) throws {
        try check(archive_write_set_format_zip(writer))
        try check(archive_write_set_format_option(writer, "zip", "encryption", "aes256"))
        try password.secret.withBytes { bytes in
            try check(archive_write_set_passphrase(writer, bytes.baseAddress?.assumingMemoryBound(to: CChar.self)))
        }
        try check(archive_write_open_fd(writer, output))
    }

    private func finish() throws {
        try control.checkCancellation()
        // libarchive doesn't encrypt zero-length files. Never publish a plain ZIP after accepting a password.
        guard hasContents else {
            throw Archiver.Failure(message: String(localized: "There’s no file content to encrypt. Leave the password blank to create a ZIP."))
        }
        try check(archive_write_close(writer))
    }

    private var writeError: POSIXError { POSIXError(POSIXErrorCode(rawValue: archive_errno(writer)) ?? .EIO) }

    private func check(_ status: Int32) throws {
        guard status == 0 else { throw writeError }
    }

    private mutating func add(_ selection: Archiver.Compression) throws {
        var names = Set<String>()
        for (item, identity) in selection.inputs {
            try control.checkCancellation()
            let source = try ChosenFile(item)
            guard source.identity == identity else { throw POSIXError(.ESTALE) }
            try source.withParent { parent, name, info in
                let path = try Self.uniqueName(name, isFolder: info.st_mode & S_IFMT == S_IFDIR, in: &names)
                let directory = FileHandle(fileDescriptor: parent, closeOnDealloc: false)
                try addTree(Entry(parent: directory, name: name, path: path), info: info)
            }
        }
    }

    /// A search can select the same name from different folders.
    private static func uniqueName(_ name: String, isFolder: Bool, in names: inout Set<String>) throws -> String {
        for number in 1...10_000 {
            let candidate = number == 1 ? name : FileOps.name(name, adding: " \(number)", keepingExtension: !isFolder)
            if names.insert(candidate.lowercased()).inserted { return candidate }
        }
        throw Archiver.Failure(message: String(localized: "No free name for “\(name)”."))
    }

    private struct Entry {
        let parent: FileHandle
        let name: String
        let path: String

        func attributes() throws -> stat {
            var info = stat()
            guard fstatat(parent.fileDescriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            return info
        }

        func openFile(_ info: stat) throws -> FileHandle {
            let flags = O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK
            let fd = openat(parent.fileDescriptor, name, info.st_mode & S_IFMT == S_IFDIR ? flags | O_DIRECTORY : flags)
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            var opened = stat()
            guard fstat(fd, &opened) == 0, FileIdentity.from(opened) == FileIdentity.from(info) else { throw POSIXError(.ESTALE) }
            return file
        }

        func copyLink(to header: OpaquePointer) throws {
            var target = [CChar](repeating: 0, count: Int(MAXPATHLEN) + 1)
            let length = readlinkat(parent.fileDescriptor, name, &target, target.count)
            guard length > 0, length < target.count else { throw POSIXError(.EINVAL) }
            archive_entry_copy_symlink(header, target)
        }
    }

    /// Hold each parent open until its last child is read. A replaced folder or link can't redirect the walk.
    private mutating func addTree(_ root: Entry, info: stat) throws {
        var pending = [Entry]()
        try add(root, info: info, pending: &pending)
        while let entry = pending.popLast() {
            try control.checkCancellation()
            try add(entry, info: entry.attributes(), pending: &pending)
        }
    }

    private mutating func add(_ entry: Entry, info: stat, pending: inout [Entry]) throws {
        try addHeader(entry, info: info)
        switch info.st_mode & S_IFMT {
        case S_IFREG:
            try addContents(entry.openFile(info), size: info.st_size)
        case S_IFDIR:
            let folder = try entry.openFile(info)
            try ChosenFile.forEachName(in: folder.fileDescriptor) { name in
                try control.checkCancellation()
                pending.append(Entry(parent: folder, name: name, path: entry.path + "/" + name))
            }
        case S_IFLNK: break
        default: throw POSIXError(.ENOTSUP)
        }
        try check(archive_write_finish_entry(writer))
        control.advance(1)
    }

    private func addHeader(_ entry: Entry, info: stat) throws {
        guard let header = archive_entry_new() else { throw POSIXError(.ENOMEM) }
        defer { archive_entry_free(header) }
        var info = info
        archive_entry_copy_stat(header, &info)
        archive_entry_copy_pathname(header, entry.path)
        if info.st_mode & S_IFMT == S_IFLNK { try entry.copyLink(to: header) }
        try check(archive_write_header(writer, header))
    }

    private mutating func addContents(_ file: FileHandle, size: Int64) throws {
        var remaining = size
        while remaining > 0 {
            try control.checkCancellation()
            let count = min(Int(remaining), Self.chunkSize)
            guard let data = try FileRead.chunk(file, upToCount: count, read: read), !data.isEmpty, data.count <= count else {
                throw POSIXError(.ESTALE)
            }
            let written = data.withUnsafeBytes { archive_write_data(writer, $0.baseAddress, $0.count) }
            guard written == data.count else { throw writeError }
            remaining -= Int64(written)
        }
        try control.checkCancellation()
        guard try FileRead.chunk(file, upToCount: 1, read: read)?.isEmpty != false else { throw POSIXError(.ESTALE) }
        if size > 0 { hasContents = true }
    }
}
