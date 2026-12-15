import CryptoKit
import Darwin
import Foundation

/// Only Strata-created upload IDs can be resumed. The sealed receipt binds one source revision to one destination.
nonisolated struct UploadReceipt: Codable, Sendable {
    let publicationID: UUID
    let uploadID: String
    var completed = false
    let fingerprint: UploadFingerprint?
    var streamSize: Int64? = nil
    var size: Int64 { fingerprint?.size ?? streamSize ?? -1 }
    let partSize: Int
    let destinationETag: String?
}

package nonisolated final class UploadJournal: Sendable {
    package static let receiptSizeLimit = 65_536
    private let storage: SecureStorage.Context
    private let owner: UUID
    let expectedSource: UploadFingerprint?
    let mayReplace: Bool
    private let requiresTicket: Bool

    package static func matches(_ data: Data, source: UploadFingerprint) -> Bool {
        guard let entry = try? JSONDecoder().decode(Lease.Entry.self, from: data) else { return false }
        return entry.receipt.fingerprint == source && entry.receipt.partSize > 0 &&
            !entry.receipt.uploadID.isEmpty && entry.identity.utf8.count == SHA256.Digest.byteCount * 2 &&
            entry.identity.allSatisfy(\.isHexDigit)
    }

    package static func ticketURL(_ id: UUID, in storage: SecureStorage.Context) -> URL {
        storage.url("UploadJobs/" + id.uuidString)
    }
    private var ticket: URL? { requiresTicket ? Self.ticketURL(owner, in: storage) : nil }
    package init(storage: SecureStorage.Context, owner: UUID, mayReplace: Bool, expectedSource: UploadFingerprint? = nil, requiresTicket: Bool = false) {
        self.requiresTicket = requiresTicket
        self.expectedSource = expectedSource
        self.mayReplace = mayReplace
        self.storage = storage
        self.owner = owner
    }

    func lease(for identity: [String]) throws -> Lease {
        let bytes = try JSONEncoder().encode([owner.uuidString] + identity)
        let hash = S3Signer.hex(SHA256.hash(data: bytes))
        return try Lease(storage: storage, owner: owner, identity: hash, ticket: ticket)
    }

    /// Keep the receipt and ticket under the same cross-process lock. A stale queued attempt checks the
    /// ticket again under this lock before it can create another remote upload.
    @discardableResult package func retire(onlyIfUnstarted: Bool = false) throws -> Bool {
        guard let ticket else { throw POSIXError(.EINVAL) }
        let lease: Lease
        do { lease = try Lease(storage: storage, owner: owner, identity: "", ticket: ticket) }
        catch is CancellationError { return true }
        if onlyIfUnstarted, try lease.hasReceipt() { return false }
        guard unlink(ticket.path) == 0 || errno == ENOENT else { throw CocoaError(.fileWriteUnknown) }
        try lease.clear()
        return true
    }

    /// A queue ticket is immutable until retirement. Its descriptor locks exactly that transfer across app
    /// instances. Standalone journals share a bounded set of locks. The OS releases either lock after a crash.
    final class Lease: Sendable {
        fileprivate struct Entry: Codable {
            let identity: String
            let receipt: UploadReceipt
        }

        private let identity: String
        private let storage: SecureStorage.Context
        private let url: URL
        private let fd: Int32

        fileprivate init(storage: SecureStorage.Context, owner: UUID, identity: String, ticket: URL?) throws {
            self.identity = identity
            let name = owner.uuidString
            self.storage = storage
            url = storage.url("Uploads/\(name)")
            let lock = ticket ?? storage.url("Uploads/lock-\(name.prefix(2))")
            let flags = O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK
            let handle = open(lock.path, ticket == nil ? flags | O_CREAT : flags, 0o600)
            guard handle >= 0 else {
                if ticket != nil, errno == ENOENT { throw CancellationError() }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            var info = stat()
            guard fstat(handle, &info) == 0, info.st_mode & S_IFMT == S_IFREG, flock(handle, LOCK_EX | LOCK_NB) == 0 else {
                close(handle)
                throw POSIXError(.EBUSY)
            }
            var named = stat()
            guard lstat(lock.path, &named) == 0, info.st_dev == named.st_dev, info.st_ino == named.st_ino else {
                close(handle)
                throw CancellationError()
            }
            fd = handle
        }

        deinit { close(fd) }

        func hasReceipt() throws -> Bool {
            var info = stat()
            if lstat(url.path, &info) == 0 { return true }
            guard errno == ENOENT else { throw CocoaError(.fileReadUnknown) }
            return false
        }

        func read() throws -> UploadReceipt? {
            var info = stat()
            if lstat(url.path, &info) != 0 {
                guard errno == ENOENT else { throw CocoaError(.fileReadUnknown) }
                return nil
            }
            guard info.st_mode & S_IFMT == S_IFREG, info.st_size <= receiptSizeLimit, let data = storage.read(url) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let entry = try JSONDecoder().decode(Entry.self, from: data)
            guard entry.identity == identity else { throw S3Error.changed }
            return entry.receipt
        }

        func save(_ receipt: UploadReceipt) throws {
            try storage.write(JSONEncoder().encode(Entry(identity: identity, receipt: receipt)), to: url)
        }

        func clear() throws {
            guard unlink(url.path) == 0 || errno == ENOENT else { throw CocoaError(.fileWriteUnknown) }
        }
    }
}
