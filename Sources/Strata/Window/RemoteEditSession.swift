import Foundation
import StrataIndex

/// Serializes editor saves. A save arriving during an upload schedules one more pass against the newly published revision.
@MainActor final class RemoteEditSession {
    enum State {
        case watching, saving, saved(String), failed(String), stopped
    }

    private var revision: SFTPEditDocument.Revision
    private let publish: (SFTPEditDocument.Revision) async throws -> SFTPEditDocument.Save
    private let update: (State) -> Void
    private var watcher: FSEventsStream?
    private(set) var work: Task<Void, Never>?
    private var pending = false
    private(set) var state: State = .watching {
        didSet { update(state) }
    }

    init(revision: SFTPEditDocument.Revision, publish: @escaping (SFTPEditDocument.Revision) async throws -> SFTPEditDocument.Save,
         update: @escaping (State) -> Void) {
        self.revision = revision
        self.publish = publish
        self.update = update
    }

    func watch(_ draft: URL) throws {
        let path = PathSpelling.system(draft.path)
        let stream = FSEventsStream()
        stream.handler = { [weak self] events in
            guard events.contains(where: { $0.mustScanSubdirectories || $0.invalidatesIndex || PathSpelling.system($0.path) == path }) else { return }
            Task { @MainActor [weak self] in self?.changed() }
        }
        guard stream.start(paths: [draft.deletingLastPathComponent().path], since: nil) else { throw POSIXError(.EIO) }
        watcher = stream
        state = .watching
    }

    func changed() {
        switch state {
        case .failed, .stopped: return
        default: break
        }
        pending = true
        guard work == nil else { return }
        let publish = publish
        work = Task { [weak self] in
            while let revision = self?.takePending() {
                do {
                    let result = try await publish(revision)
                    guard !Task.isCancelled, let self else { return }
                    switch result {
                    case .unchanged: state = lastBackup.map(State.saved) ?? .watching
                    case let .published(next, previous):
                        self.revision = next
                        lastBackup = previous
                        state = .saved(previous)
                    }
                } catch {
                    guard !Task.isCancelled, let self else { return }
                    let recovery = (error as? LocalizedError)?.recoverySuggestion
                    pending = false
                    work = nil
                    state = .failed([RemoteFiles.message(for: error), recovery].compactMap { $0 }.joined(separator: "\n"))
                    return
                }
            }
            self?.work = nil
        }
    }

    private var lastBackup: String?

    private func takePending() -> SFTPEditDocument.Revision? {
        guard pending, !Task.isCancelled else { return nil }
        pending = false
        state = .saving
        return Task.isCancelled ? nil : revision
    }

    func retry() {
        guard case .failed = state else { return }
        state = .watching
        changed()
    }

    func stop() {
        watcher?.stop()
        watcher = nil
        pending = false
        work?.cancel()
        work = nil
        state = .stopped
    }

    isolated deinit { work?.cancel() }
}
