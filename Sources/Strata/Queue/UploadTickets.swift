import Foundation

/// A pending single-file upload can be offered again after launch. Opening the app only reads the local ledger.
package nonisolated struct UploadTicket: Codable, Sendable {
    let id: UUID
    let source: URL
    let folder: URL
    let server: RemoteServer
    let mayReplace: Bool
    package let fingerprint: UploadFingerprint

    package static func decode(_ data: Data, id: UUID) -> Self? {
        guard let ticket = try? JSONDecoder().decode(Self.self, from: data), ticket.id == id,
              ticket.source.isFileURL, ticket.folder.isFileURL,
              ticket.server.kind.isObjectStorage, ticket.server.validate() == nil else { return nil }
        return ticket
    }
}

package actor UploadTickets {
    private nonisolated let storage: SecureStorage.Context
    nonisolated func journal(for ticket: UploadTicket) -> UploadJournal {
        UploadJournal(storage: storage, owner: ticket.id, mayReplace: ticket.mayReplace, expectedSource: ticket.fingerprint, requiresTicket: true)
    }

    init(storage: SecureStorage.Context) {
        self.storage = storage
    }

    private func url(_ id: UUID) -> URL { UploadJournal.ticketURL(id, in: storage) }

    func create(source: URL, folder: URL, server: RemoteServer, mayReplace: Bool) throws -> UploadTicket? {
        var info = stat()
        guard lstat(source.path, &info) == 0 else { throw CocoaError(.fileReadNoSuchFile) }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_size >= S3Client.multipartThreshold else { return nil }
        let ticket = UploadTicket(id: UUID(), source: source, folder: folder, server: server, mayReplace: mayReplace, fingerprint: UploadFingerprint(info))
        try storage.write(JSONEncoder().encode(ticket), to: url(ticket.id))
        return ticket
    }

    func validate(_ ticket: UploadTicket) throws {
        var info = stat()
        guard FileManager.default.fileExists(atPath: url(ticket.id).path), lstat(ticket.source.path, &info) == 0, ticket.fingerprint == UploadFingerprint(info) else { throw S3Error.changed }
    }

    func remove(_ ticket: UploadTicket) throws {
        try journal(for: ticket).retire()
    }

    func pending() throws -> [UploadTicket] {
        let directory = storage.url("UploadJobs", isDirectory: true)
        // A listing can spell the parent differently (for example, /private/var for /var).
        // Keep the storage root's spelling so the seal authenticates the same relative name.
        return try FileManager.default.contentsOfDirectory(atPath: directory.path).compactMap { name in
            guard let id = UUID(uuidString: name), name == id.uuidString,
                  let data = storage.read(directory.appending(path: name, directoryHint: .notDirectory)) else { return nil }
            return UploadTicket.decode(data, id: id)
        }
    }
}
