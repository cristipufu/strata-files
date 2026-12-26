import Foundation

/// Only a continuously open directory can provide fresh evidence that a name still refers to it.
/// A saved identity, including one used for Undo, must keep matching its original birth time.
nonisolated package final class OpenDirectory: Sendable {
    private let descriptor: Int32
    package let original: FileIdentity

    package init(taking descriptor: Int32) throws {
        do {
            original = try FileIdentity.read(descriptor: descriptor)
            self.descriptor = descriptor
        } catch {
            close(descriptor)
            throw error
        }
    }

    convenience init(in parent: Int32, named name: String, matching expected: FileIdentity) throws {
        let opened = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard opened >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        try self.init(taking: opened)
        guard original == expected else { throw FileIdentity.Mismatch() }
    }

    deinit { close(descriptor) }

    package func withDescriptor<T>(_ body: (Int32) throws -> T) rethrows -> T {
        try withExtendedLifetime(self) { try body(descriptor) }
    }

    package func verify(reopened: Int32) throws {
        try verify(on: reopened) { try FileIdentity.read(descriptor: reopened) }
    }

    package func verify(in parent: Int32, named name: String) throws {
        try verify(on: parent) { try FileIdentity.read(in: parent, named: name) }
    }

    private func verify(on volume: Int32, named: () throws -> FileIdentity) throws {
        let held = try FileIdentity.read(descriptor: descriptor)
        try Self.verifyContinuity(from: original, to: held) {
            try Self.mount(of: descriptor) == Self.mount(of: volume)
        }
        // Check the name last, after any potentially slow volume queries.
        guard try named() == held else { throw FileIdentity.Mismatch() }
    }

    // Samba can derive creation time from a folder’s changing contents. Only accept that
    // change on an open descriptor with stable identifiers on the same mount.
    static func verifyContinuity(from original: FileIdentity, to held: FileIdentity, sameMount: () throws -> Bool) throws {
        guard held.device == original.device, held.inode == original.inode else { throw FileIdentity.Mismatch() }
        if held == original { return }
        guard held.inode != 0, try sameMount() else { throw FileIdentity.Mismatch() }
    }

    private static func mount(of descriptor: Int32) throws -> (Int32, Int32) {
        var volume = statfs()
        guard fstatfs(descriptor, &volume) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return volume.f_fsid.val
    }
}
