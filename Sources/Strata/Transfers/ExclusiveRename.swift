import Foundation

/// A move that never asks to replace an existing item. Paths can be relative to pinned directories,
/// or absolute for a transfer that already owns its paths.
nonisolated enum ExclusiveRename {
    static func move(_ source: String, in from: Int32, to target: String, in to: Int32, expected: FileIdentity?,
                     supportsExclusiveRename: Bool = true, afterReservation: () throws -> Void = {}) throws {
        if let expected, try FileIdentity.read(in: from, named: source) != expected { throw POSIXError(.ESTALE) }
        if supportsExclusiveRename {
            if renameatx_np(from, source, to, target, UInt32(RENAME_EXCL)) == 0 { return }
            let code = errno
            guard code == ENOTSUP || code == EINVAL else { throw error(code) }
        }

        // ExFAT has no exclusive rename. Claim the name first, then replace only our empty reservation.
        var info = stat()
        guard fstatat(from, source, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw error() }
        let identity = FileIdentity.from(info)
        guard expected == nil || identity == expected else { throw POSIXError(.ESTALE) }
        let reservation = try Reservation(target, in: to, directory: info.st_mode & S_IFMT == S_IFDIR)
        defer { close(reservation.descriptor) }
        do {
            try afterReservation()
            guard try FileIdentity.read(in: from, named: source) == identity, reservation.stillOwned else {
                throw POSIXError(.ESTALE)
            }
            guard renameat(from, source, to, target) == 0 else { throw error() }
        } catch {
            reservation.discard()
            throw error
        }
    }

    private struct Reservation {
        let parent: Int32
        let name: String
        let descriptor: Int32
        let directory: Bool

        init(_ name: String, in parent: Int32, directory: Bool) throws {
            self.name = name
            self.parent = parent
            self.directory = directory
            if directory {
                guard mkdirat(parent, name, 0o700) == 0 else { throw error() }
                descriptor = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            } else {
                descriptor = openat(parent, name, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
            }
            guard descriptor >= 0 else { throw error() }
        }

        var stillOwned: Bool {
            var held = stat(), named = stat()
            guard fstat(descriptor, &held) == 0, directory || held.st_size == 0,
                  fstatat(parent, name, &named, AT_SYMLINK_NOFOLLOW) == 0 else { return false }
            return FileIdentity.from(held) == FileIdentity.from(named)
        }

        func discard() {
            if stillOwned { unlinkat(parent, name, directory ? AT_REMOVEDIR : 0) }
        }
    }

    private static func error(_ code: Int32 = errno) -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
}
