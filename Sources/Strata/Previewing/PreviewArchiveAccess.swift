import StrataModel
import StrataArchives
import AppKit

/// Password and source ownership last only as long as this preview's archive. No credential is persisted.
@MainActor final class PreviewArchiveAccess {
    typealias Reader = @MainActor (FileReadSource, [String]?, Bool, String?) async throws -> [ArchiveRecord]
    /// Its last argument says whether the copy is a preview's, taken from the cache (`PreviewArchiveLease.stream`).
    typealias Copier = @MainActor (FileReadSource, [String], URL, String?, Bool) async throws
        -> PreviewArchiveLease
    private let reader: Reader
    private let copier: Copier
    private(set) var source: FileReadSource?
    private var passwords: ArchivePasswordSession?
    var requestPassword: ArchivePasswordSession.Prompt?
    var cancelPassword: (() -> Void)?

    init(reader: @escaping Reader = {
             try await ArchiveReader.read($0, member: $1, directory: $2, password: $3)
         },
         copier: @escaping Copier = {
             try await PreviewArchiveLease.stream(member: $1, in: $2, source: $0, password: $3, cached: $4)
         }) {
        self.reader = reader
        self.copier = copier
    }

    func reset(_ source: FileReadSource? = nil) {
        self.source = source
        passwords?.invalidate()
        passwords = source.map { ArchivePasswordSession(name: $0.chosen.url.lastPathComponent) }
        cancelPassword?()
    }

    func read(member: [String]? = nil, directory: Bool = false, prompt: Bool = true) async throws -> [ArchiveRecord] {
        try await withPassword(prompt: prompt) { try await self.reader($0, member, directory, $1) }
    }

    func copy(member: [String], into folder: URL, cached: Bool) async throws -> PreviewArchiveLease {
        try await withPassword(prompt: true) { try await self.copier($0, member, folder, $1, cached) }
    }

    /// Runs `read` with the password the archive takes, asking for it when the archive says so.
    private func withPassword<T>(prompt: Bool, _ read: (FileReadSource, String?) async throws -> T)
        async throws -> T {
        guard let source, let passwords else { throw ArchiveReadError.unreadable }
        let result = try await passwords.perform(asking: prompt ? requestPassword : nil) { try await read(source, $0) }
        try passwords.checkActive()
        return result
    }
}
