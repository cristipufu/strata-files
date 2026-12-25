import Foundation

/// A move that never asks to replace an existing item. Paths can be relative to pinned directories,
/// or absolute for a transfer that already owns its paths.
nonisolated enum ExclusiveRename {
    typealias Attempt = @Sendable (_ from: Int32, _ source: String, _ to: Int32, _ target: String) throws -> Void

    private struct NoFreeName: LocalizedError {
        let name: String
        var errorDescription: String? { String(localized: "No free name for “\(name)”.") }
    }

    /// Only a collision permits another name. Permission errors and changed ownership stop the operation.
    static func claim<Result>(_ name: String, keepingExtension: Bool, attempt: (String) throws -> Result) throws -> Result {
        let maximumAttempts = 10_000
        for number in 1...maximumAttempts {
            let candidate = number == 1 ? name : FileOps.name(name, adding: " \(number)", keepingExtension: keepingExtension)
            do { return try attempt(candidate) }
            catch let failure as POSIXError where failure.code == .EEXIST { continue }
        }
        throw NoFreeName(name: name)
    }

    static func native(_ from: Int32, _ source: String, _ to: Int32, _ target: String) throws {
        guard renameatx_np(from, source, to, target, UInt32(RENAME_EXCL)) == 0 else { throw error() }
    }

    static func move(_ source: String, in from: Int32, to target: String, in to: Int32, expected: FileIdentity?,
                     using attempt: Attempt? = native, beforeReservation: () throws -> Void = {},
                     afterReservation: () throws -> Void = {}) throws {
        if let expected, try FileIdentity.read(in: from, named: source) != expected { throw POSIXError(.ESTALE) }
        if let attempt {
            do {
                try attempt(from, source, to, target)
                return
            } catch let error as POSIXError {
                guard unsupported(error) else { throw error }
            }
        }

        // Claim the name first, then replace only our empty reservation.
        try beforeReservation()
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

    static func unsupported(_ error: POSIXError) -> Bool {
        [.ENOTSUP, .EOPNOTSUPP, .ENOSYS, .EINVAL].contains(error.code)
    }

    /// Shares with name-based file numbers cannot identify a version after a move. Check a disposable
    /// file inside the new recovery directory before moving either version of the user's file.
    static func verifyStableIdentity(in directory: Int32) throws {
        let probe = try Reservation("probe", in: directory, directory: false)
        defer { close(probe.descriptor) }
        let destination = "moved-probe"
        var name = probe.name
        do {
            let identity = try probe.identity(at: name)
            try move(name, in: directory, to: destination, in: directory, expected: identity, using: nil)
            name = destination
            guard try probe.identity(at: name) == identity else { throw POSIXError(.ENOTSUP) }
        } catch {
            probe.discard(at: name)
            throw error
        }
        try probe.remove(at: name)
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

        var stillOwned: Bool { (try? identity(at: name)) != nil }

        func identity(at path: String) throws -> FileIdentity {
            var held = stat()
            guard fstat(descriptor, &held) == 0 else { throw error() }
            let identity = FileIdentity.from(held)
            guard directory || held.st_size == 0,
                  try FileIdentity.read(in: parent, named: path) == identity else { throw POSIXError(.ESTALE) }
            return identity
        }

        func remove(at path: String) throws {
            _ = try identity(at: path)
            guard unlinkat(parent, path, directory ? AT_REMOVEDIR : 0) == 0 else { throw error() }
        }

        func discard(at path: String? = nil) {
            try? remove(at: path ?? name)
        }
    }

    private static func error() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
