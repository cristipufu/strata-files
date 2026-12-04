import Foundation

/// A pending single-file upload can be offered again after launch. Opening the app only reads the local ledger.
package nonisolated struct UploadTicket: Codable, Sendable {
    let id: UUID
    let source: URL
    let folder: URL
    let server: RemoteServer
    let mayReplace: Bool
    let fingerprint: UploadFingerprint
}

package actor UploadTickets {
    private nonisolated let storage: SecureStorage.Context
    nonisolated func journal(for ticket: UploadTicket) -> UploadJournal {
        UploadJournal(storage: storage, owner: ticket.id, mayReplace: ticket.mayReplace, expectedSource: ticket.fingerprint)
    }

    init(storage: SecureStorage.Context) {
        self.storage = storage
    }

    private func url(_ id: UUID) -> URL { storage.url("UploadJobs/" + id.uuidString) }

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
        guard unlink(url(ticket.id).path) == 0 || errno == ENOENT else { throw CocoaError(.fileWriteUnknown) }
        try journal(for: ticket).retire()
    }

    func pending() throws -> [UploadTicket] {
        let directory = storage.url("UploadJobs", isDirectory: true)
        return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).compactMap { file in
            guard let id = UUID(uuidString: file.lastPathComponent), let data = storage.read(file),
                  let ticket = try? JSONDecoder().decode(UploadTicket.self, from: data), ticket.id == id,
                  ticket.source.isFileURL, ticket.folder.isFileURL, ticket.server.validate() == nil else { return nil }
            return ticket
        }
    }
}
