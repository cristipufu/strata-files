import Foundation

/// A directory descriptor binds each operation to the folder it opened, even if a mount or a parent changes.
private nonisolated final class RecoveryDirectory {
    let fd: Int32
    let url: URL
    private let rename: ExclusiveRename.Attempt

    init(_ url: URL, parent: Int32 = AT_FDCWD, rename: @escaping ExclusiveRename.Attempt = ExclusiveRename.native) throws {
        self.url = url
        self.rename = rename
        fd = openat(parent, parent == AT_FDCWD ? url.path : url.lastPathComponent,
                    O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Self.error() }
    }

    deinit { close(fd) }

    static func error() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

    func info(_ name: String) throws -> stat {
        var info = stat()
        guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw Self.error() }
        return info
    }

    func identity() throws -> FileIdentity {
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw Self.error() }
        let identity = FileIdentity.from(info)
        guard FileIdentity.read(url.path) == identity else { throw POSIXError(.ESTALE) }
        return identity
    }

    func identityKey() throws -> String {
        let identity = try identity()
        var volume = statfs()
        guard fstatfs(fd, &volume) == 0 else { throw Self.error() }
        // Network device numbers can change across mounts. Bind the inode to the mounted share.
        if volume.f_flags & UInt32(MNT_LOCAL) == 0 {
            let mount = withUnsafeBytes(of: &volume.f_mntfromname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            guard !mount.isEmpty else { throw POSIXError(.ESTALE) }
            return identity.historyKey(volumeID: mount)
        }
        guard let key = identity.historyKey(at: url.path) else { throw POSIXError(.ESTALE) }
        return key
    }

    func itemIfPresent(_ name: String) throws -> stat? {
        do { return try info(name) }
        catch let error as POSIXError where error.code == .ENOENT { return nil }
    }

    func discard(_ name: String, matching revision: ReplacementRevision) throws {
        let disposable = "discard-" + name
        try move(name, to: self, as: disposable, matching: revision)
        guard revision.matches(try info(disposable)) else { throw POSIXError(.ESTALE) }
        guard unlinkat(fd, disposable, 0) == 0 else {
            let error = Self.error()
            try move(disposable, to: self, as: name, matching: revision)
            throw error
        }
    }

    func finishDisposal(_ name: String, matching revision: ReplacementRevision) throws {
        let disposable = "discard-" + name
        guard let quarantined = try itemIfPresent(disposable) else { return }
        guard revision.matches(quarantined), try itemIfPresent(name) == nil else { throw POSIXError(.ESTALE) }
        guard unlinkat(fd, disposable, 0) == 0 else { throw Self.error() }
    }

    func move(_ name: String, to other: RecoveryDirectory, as target: String, matching revision: ReplacementRevision,
              control: TransferControl? = nil, beforeReservation: () throws -> Void = {}) throws {
        let subject = try info(name)
        guard revision.matches(subject) else { throw POSIXError(.ESTALE) }
        if control?.isCancelled == true { throw CancellationError() }
        try ExclusiveRename.move(name, in: fd, to: target, in: other.fd, expected: FileIdentity.from(subject),
                                 using: rename, beforeReservation: beforeReservation) {
            _ = try identity()
            if other !== self { _ = try other.identity() }
            guard revision.matches(try info(name)) else { throw POSIXError(.ESTALE) }
            if control?.isCancelled == true { throw CancellationError() }
        }
    }
}

/// A decision follows the selected directory entry and its parent. Regular files also have
/// a revision so an edit in place invalidates the decision even when the inode stays put.
package nonisolated struct ReplacementSnapshot: Equatable, Sendable {
    let parent: FileIdentity
    let identity: FileIdentity
    let revision: ReplacementRevision?

    package init?(_ file: URL) {
        guard let parent = FileIdentity.read(file.deletingLastPathComponent().path),
              let entry = ReplacementRevision.inspect(file) else { return nil }
        self.parent = parent
        identity = entry.identity
        revision = entry.revision
    }

    func ownsParent(of destination: URL) -> Bool {
        return FileIdentity.read(destination.deletingLastPathComponent().path) == parent
    }

    func canRestore(from backup: URL, to destination: URL) -> Bool {
        guard let entry = ReplacementRevision.inspect(backup), entry.identity == identity, entry.revision == revision else { return false }
        return ownsParent(of: destination)
    }
}

package nonisolated struct ReplacementRevision: Codable, Equatable, Sendable {
    private let inode: ino_t
    private let birth, birthNS: Int
    private let size: off_t
    private let modified, modifiedNS: Int
    init(_ info: stat) {
        inode = info.st_ino
        birth = info.st_birthtimespec.tv_sec
        birthNS = info.st_birthtimespec.tv_nsec
        size = info.st_size
        modified = info.st_mtimespec.tv_sec
        modifiedNS = info.st_mtimespec.tv_nsec
    }

    fileprivate static func inspect(_ file: URL) -> (identity: FileIdentity, revision: Self?)? {
        var info = stat()
        guard lstat(file.path, &info) == 0 else { return nil }
        return (FileIdentity.from(info), info.st_mode & S_IFMT == S_IFREG ? Self(info) : nil)
    }

    package static func read(_ file: URL) -> Self? { inspect(file)?.revision }

    fileprivate func matches(_ info: stat) -> Bool { info.st_mode & S_IFMT == S_IFREG && Self(info) == self }
}

/// One sealed receipt per overwrite. Only completed transactions expire. An ambiguous remote reply
/// leaves the previous file and its recovery location available for manual recovery.
package nonisolated final class ReplacementRecovery: Sendable {
    package static let retention: TimeInterval = 7 * 24 * 60 * 60
    private static let prefix = ".strata-recovery-"
    let storage: SecureStorage.Context
    private let rename: ExclusiveRename.Attempt
    private let ledger: URL
    private let now: @Sendable () -> Date

    package convenience init(storage: SecureStorage.Context, now: @escaping @Sendable () -> Date = Date.init) {
        self.init(storage: storage, now: now, rename: ExclusiveRename.native)
    }

    init(storage: SecureStorage.Context, now: @escaping @Sendable () -> Date = Date.init,
         rename: @escaping ExclusiveRename.Attempt) {
        self.storage = storage
        self.rename = rename
        ledger = storage.directory.appending(path: "Replacements", directoryHint: .isDirectory)
        self.now = now
    }

    /// The lock lives on this Mac so a disconnected server cannot hold it. Replacing the sealed
    /// receipt never changes the inode used to coordinate maintenance with a running transfer.
    fileprivate final class Lease: Sendable {
        private let fd: Int32
        let file: URL

        init(file: URL, create: Bool, shared: Bool) throws {
            self.file = file
            let flags = O_RDWR | O_CLOEXEC | O_NOFOLLOW | (create ? O_CREAT | O_EXCL : 0)
            let opened = open(file.path, flags, 0o600)
            guard opened >= 0 else { throw RecoveryDirectory.error() }
            guard flock(opened, (shared ? LOCK_SH : LOCK_EX) | LOCK_NB) == 0 else {
                let error = RecoveryDirectory.error()
                close(opened)
                throw error
            }
            fd = opened
        }

        deinit { close(fd) }
    }

    private func lock(_ id: UUID, create: Bool = false, shared: Bool = false) throws -> Lease {
        if create { storage.makeFolder(ledger) }
        return try Lease(file: ledger.appending(path: id.uuidString + ".lock"), create: create, shared: shared)
    }

    package final class Access: Sendable {
        fileprivate let leases: [Lease]
        fileprivate init(_ leases: [Lease]) { self.leases = leases }
    }

    /// Expiration takes an exclusive lease. Undo and Redo keep shared leases through all their moves,
    /// including a cross-volume copy that can take longer than the remaining Undo period.
    @concurrent package func access(for replacements: [HistoryMove]) async throws -> Access {
        var leases: [Lease] = []
        for pair in replacements {
            let backup = URL(fileURLWithPath: pair.to)
            guard let id = Self.id(for: backup) else { continue }
            let lease = try lock(id, shared: true)
            guard let receipt = record(for: backup), receipt.destination.path == pair.from,
                  receipt.committed, now() < receipt.expires else { throw POSIXError(.ESTALE) }
            let parent = try ownedParent(receipt)
            _ = try directory(receipt, parent: parent)
            leases.append(lease)
        }
        return Access(leases)
    }

    private struct Receipt: Codable {
        let id: UUID
        let destination: URL
        let directoryKey: String
        let parentKey: String
        let previous: ReplacementRevision
        let incoming: ReplacementRevision
        let expires: Date
        var committed = false
        var tracksUndo: Bool?

        var folder: URL { destination.deletingLastPathComponent().appending(path: prefix + id.uuidString) }
        var backup: URL { folder.appending(path: "previous") }
    }

    struct Unavailable: Error { let underlying: Error }
    struct Uncertain: LocalizedError {
        let backup: URL
        var errorDescription: String? { String(localized: "Check the destination before retrying. The recovery file is at “\(backup.path)”.") }
    }

    private func ticket(_ id: UUID) -> URL { ledger.appending(path: id.uuidString) }
    private func save(_ receipt: Receipt) throws {
        let file = ticket(receipt.id)
        try storage.write(JSONEncoder().encode(receipt), to: file)
        // The sealed file and its directory entry must reach the local disk before changing the share.
        let directory = try RecoveryDirectory(ledger)
        let fd = openat(directory.fd, file.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw RecoveryDirectory.error() }
        defer { close(fd) }
        guard fsync(fd) == 0, fsync(directory.fd) == 0 else { throw RecoveryDirectory.error() }
    }
    private func load(_ id: UUID) -> Receipt? {
        guard let data = storage.read(ticket(id)) else { return nil }
        return Self.decode(data, id: id)
    }

    package static func recognizes(_ data: Data, id: UUID) -> Bool { decode(data, id: id) != nil }

    private static func decode(_ data: Data, id: UUID) -> Receipt? {
        guard let receipt = try? JSONDecoder().decode(Receipt.self, from: data), receipt.id == id,
              receipt.destination.isFileURL, !receipt.parentKey.isEmpty, !receipt.directoryKey.isEmpty else { return nil }
        return receipt
    }
    static func id(for backup: URL) -> UUID? {
        let folder = backup.deletingLastPathComponent().lastPathComponent
        guard backup.lastPathComponent == "previous", folder.hasPrefix(prefix) else { return nil }
        return UUID(uuidString: String(folder.dropFirst(prefix.count)))
    }

    private func ownedParent(_ receipt: Receipt) throws -> RecoveryDirectory {
        let parent = try RecoveryDirectory(receipt.destination.deletingLastPathComponent(), rename: rename)
        guard try parent.identityKey() == receipt.parentKey else { throw POSIXError(.ESTALE) }
        return parent
    }

    private func directory(_ receipt: Receipt, parent: RecoveryDirectory) throws -> RecoveryDirectory {
        let dir = try RecoveryDirectory(receipt.folder, parent: parent.fd, rename: rename)
        guard try dir.identityKey() == receipt.directoryKey else { throw POSIXError(.ESTALE) }
        return dir
    }

    private func reserve(id: UUID, destination: URL, previous: ReplacementRevision, incoming: ReplacementRevision,
                         parent: RecoveryDirectory) throws -> (Receipt, RecoveryDirectory) {
        let name = Self.prefix + id.uuidString
        let parentKey = try parent.identityKey()
        let url = parent.url.appending(path: name)
        guard mkdirat(parent.fd, name, 0o700) == 0 else { throw RecoveryDirectory.error() }
        let dir = try RecoveryDirectory(url, parent: parent.fd, rename: rename)
        var info = stat()
        guard fstat(dir.fd, &info) == 0 else { throw RecoveryDirectory.error() }
        do {
            let key = try dir.identityKey()
            let receipt = Receipt(id: id, destination: destination, directoryKey: key, parentKey: parentKey,
                                  previous: previous, incoming: incoming, expires: now().addingTimeInterval(Self.retention))
            try save(receipt)
            return (receipt, dir)
        } catch {
            if FileIdentity.read(url.path) == FileIdentity.from(info), unlinkat(parent.fd, name, AT_REMOVEDIR) == 0 {
                _ = unlink(ticket(id).path)
            }
            throw error
        }
    }

    func install(_ source: URL, at destination: URL, previous: ReplacementRevision, incoming: ReplacementRevision,
                 expectedParent: FileIdentity?, control: TransferControl) throws -> (backup: URL, expires: Date) {
        if control.isCancelled { throw CancellationError() }
        let parent = try RecoveryDirectory(destination.deletingLastPathComponent(), rename: rename)
        if let expectedParent, try parent.identity() != expectedParent { throw POSIXError(.ESTALE) }
        let sourceParent = try RecoveryDirectory(source.deletingLastPathComponent(), rename: rename)
        let name = destination.lastPathComponent
        guard previous.matches(try parent.info(name)), incoming.matches(try sourceParent.info(source.lastPathComponent)) else {
            throw POSIXError(.ESTALE)
        }
        let id = UUID()
        let lease: Lease
        do { lease = try lock(id, create: true) } catch { throw Unavailable(underlying: error) }
        defer { withExtendedLifetime(lease) {} }
        var receipt: Receipt
        let dir: RecoveryDirectory
        do {
            (receipt, dir) = try reserve(id: id, destination: destination, previous: previous, incoming: incoming, parent: parent)
        } catch {
            _ = unlink(lease.file.path)
            throw Unavailable(underlying: error)
        }

        var parked = false
        do {
            try parent.move(name, to: dir, as: "previous", matching: previous, control: control) {
                try ExclusiveRename.verifyStableIdentity(in: dir.fd)
            }
            parked = true
            try requireBackup(receipt, in: dir)
            try sourceParent.move(source.lastPathComponent, to: parent, as: name, matching: incoming, control: control) {
                try requireBackup(receipt, in: dir)
            }
        } catch {
            try restore(receipt, parent: parent, dir: dir, parked: parked)
            retireEmpty(receipt, parent: parent, lease: lease)
            if let error = error as? POSIXError, ExclusiveRename.unsupported(error) {
                throw Unavailable(underlying: error)
            }
            throw error
        }
        do {
            try requireBackup(receipt, in: dir)
            guard incoming.matches(try parent.info(name)) else { throw POSIXError(.ESTALE) }
            receipt.committed = true
            try save(receipt)
        } catch { throw Uncertain(backup: receipt.backup) }
        return (receipt.backup, receipt.expires)
    }

    private func requireBackup(_ receipt: Receipt, in dir: RecoveryDirectory) throws {
        _ = try dir.identity()
        guard receipt.previous.matches(try dir.info("previous")) else { throw POSIXError(.ESTALE) }
    }

    /// The server may have parked the original even if its reply was lost.
    /// A refusal before it moved leaves the recovery slot empty.
    private func restore(_ receipt: Receipt, parent: RecoveryDirectory, dir: RecoveryDirectory, parked: Bool) throws {
        let name = receipt.destination.lastPathComponent
        do {
            if !parked, try dir.itemIfPresent("previous") == nil { return }
            try dir.move("previous", to: parent, as: name, matching: receipt.previous)
            guard receipt.previous.matches(try parent.info(name)) else { throw POSIXError(.ESTALE) }
        } catch { throw Uncertain(backup: receipt.backup) }
    }

    private func record(for backup: URL) -> Receipt? {
        guard let id = Self.id(for: backup), let receipt = load(id), receipt.backup.path == backup.path else { return nil }
        return receipt
    }

    func available(_ backup: URL, at destination: URL) -> Bool {
        guard let receipt = record(for: backup), receipt.committed, now() < receipt.expires,
              destination.lexicallyStandardized.path == receipt.destination.lexicallyStandardized.path, let parent = try? ownedParent(receipt), let dir = try? directory(receipt, parent: parent),
              let previous = try? dir.info("previous"), receipt.previous.matches(previous) else { return false }
        return ReplacementRevision.read(destination) == receipt.incoming
    }

    @concurrent package func allowsUndo(_ replacements: [HistoryMove]) async -> Bool {
        for move in replacements {
            let backup = URL(fileURLWithPath: move.to)
            if Self.id(for: backup) != nil, !available(backup, at: URL(fileURLWithPath: move.from)) { return false }
        }
        return true
    }

    /// Undo keeps the installed copy in a separate slot so Redo works on the same trashless share.
    func parkForUndo(_ destination: URL, backup: URL) throws -> URL {
        guard available(backup, at: destination), var receipt = record(for: backup) else { throw POSIXError(.ESTALE) }
        let lease = try lock(receipt.id, shared: true)
        defer { withExtendedLifetime(lease) {} }
        let parent = try ownedParent(receipt), dir = try directory(receipt, parent: parent)
        guard receipt.incoming.matches(try parent.info(destination.lastPathComponent)) else { throw POSIXError(.ESTALE) }
        let parked = dir.url.appending(path: "incoming")
        if receipt.tracksUndo != true {
            receipt.tracksUndo = true
            try save(receipt)
        }
        try parent.move(destination.lastPathComponent, to: dir, as: "incoming", matching: receipt.incoming)
        guard let moved = try? dir.info("incoming"), receipt.incoming.matches(moved) else {
            throw Uncertain(backup: parked)
        }
        return parked
    }

    private func retireEmpty(_ receipt: Receipt, parent: RecoveryDirectory, lease: Lease) {
        guard (try? directory(receipt, parent: parent)) != nil,
              unlinkat(parent.fd, receipt.folder.lastPathComponent, AT_REMOVEDIR) == 0 else { return }
        if unlink(ticket(receipt.id).path) == 0 { _ = unlink(lease.file.path) }
    }

    /// Missing mounts and ambiguous publications retain their receipts. Only the two recorded names
    /// inside the original directory can expire. A changed file or an unexpected child stays there.
    @discardableResult
    @concurrent package func expire() async -> [URL] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: ledger.path) else { return [] }
        var attention: [URL] = []
        for name in names {
            guard !Task.isCancelled else { break }
            guard let id = UUID(uuidString: name), let lease = try? lock(id) else { continue }
            defer { withExtendedLifetime(lease) {} }
            guard let receipt = load(id), !receipt.committed || receipt.tracksUndo == true || now() >= receipt.expires,
                  let parent = try? ownedParent(receipt), let dir = try? self.directory(receipt, parent: parent) else { continue }
            if !receipt.committed {
                if let path = recoverInterrupted(receipt, parent: parent, dir: dir, lease: lease) { attention.append(path) }
                continue
            }
            do {
                if receipt.tracksUndo == true, let previous = try dir.itemIfPresent("previous"),
                   let incoming = try dir.itemIfPresent("incoming") {
                    // Undo was interrupted between parking the new version and restoring the previous one.
                    guard receipt.previous.matches(previous), receipt.incoming.matches(incoming),
                          try parent.itemIfPresent(receipt.destination.lastPathComponent) == nil else {
                        attention.append(dir.url)
                        continue
                    }
                    try dir.move("previous", to: parent, as: receipt.destination.lastPathComponent, matching: receipt.previous)
                }
                guard now() >= receipt.expires else { continue }
                try dir.finishDisposal("previous", matching: receipt.previous)
                try dir.finishDisposal("incoming", matching: receipt.incoming)
                let old = try dir.itemIfPresent("previous"), new = try dir.itemIfPresent("incoming")
                let installed = try parent.itemIfPresent(receipt.destination.lastPathComponent)
                if old != nil, new == nil, installed != nil {
                    try dir.discard("previous", matching: receipt.previous)
                } else if new != nil, old == nil, let installed, receipt.previous.matches(installed) {
                    try dir.discard("incoming", matching: receipt.incoming)
                } else if new != nil || old != nil {
                    attention.append(dir.url)
                }
                retireEmpty(receipt, parent: parent, lease: lease)
            } catch { attention.append(dir.url) }
        }
        return attention
    }

    private func recoverInterrupted(_ receipt: Receipt, parent: RecoveryDirectory, dir: RecoveryDirectory, lease: Lease) -> URL? {
        let name = receipt.destination.lastPathComponent
        do {
            let previous = try dir.itemIfPresent("previous")
            let installed = try parent.itemIfPresent(name)
            if let previous {
                guard receipt.previous.matches(previous), installed == nil else { return receipt.backup }
                try dir.move("previous", to: parent, as: name, matching: receipt.previous)
            }
            guard receipt.previous.matches(try parent.info(name)) else { return dir.url }
            retireEmpty(receipt, parent: parent, lease: lease)
            return nil
        } catch { return dir.url }
    }

}

nonisolated extension ReplacementRecovery {
    /// The staged copy and destination are siblings. An atomic exchange leaves the displaced file
    /// available for inspection before discarding it. Refuse on filesystems without atomic exchange.
    static func installPermanently(_ staged: URL, at destination: URL, expected: ReplacementRevision?, incoming: FileIdentity?) throws {
        let parent = try RecoveryDirectory(destination.deletingLastPathComponent())
        let old = destination.lastPathComponent, new = staged.lastPathComponent
        guard staged.deletingLastPathComponent().path == parent.url.path, let expected, let incoming,
              expected.matches(try parent.info(old)), FileIdentity.from(try parent.info(new)) == incoming else { throw POSIXError(.ESTALE) }
        guard renameatx_np(parent.fd, new, parent.fd, old, UInt32(RENAME_SWAP)) == 0 else {
            let error = RecoveryDirectory.error()
            guard let original = try? parent.info(old), expected.matches(original),
                  let copy = try? parent.info(new), FileIdentity.from(copy) == incoming else { throw Uncertain(backup: staged) }
            throw error
        }
        guard let displaced = try? parent.info(new), let installed = try? parent.info(old),
              FileIdentity.from(installed) == incoming else { throw Uncertain(backup: staged) }
        guard expected.matches(displaced) else {
            // Another writer won the race before the swap. Return their version if both names still match.
            guard let current = try? parent.info(old), FileIdentity.from(current) == incoming,
                  let parked = try? parent.info(new), FileIdentity.from(parked) == FileIdentity.from(displaced),
                  renameatx_np(parent.fd, new, parent.fd, old, UInt32(RENAME_SWAP)) == 0 else { throw Uncertain(backup: staged) }
            throw POSIXError(.ESTALE)
        }
        guard unlinkat(parent.fd, new, 0) == 0 else { throw Uncertain(backup: staged) }
    }
}
