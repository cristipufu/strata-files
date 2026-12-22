import Foundation

/// A pane owns one asynchronous folder opening. Leaving the pane's destination, closing it or starting another
/// opening discards late results even when the underlying I/O cannot stop immediately.
@MainActor final class FolderOpenSession {
    final class Request {
        let requiresVisibleTab: Bool

        init(requiresVisibleTab: Bool) { self.requiresVisibleTab = requiresVisibleTab }
    }
    struct Notice {
        let symbol: String
        let text: String
    }

    private(set) var revision = 0
    private(set) var request: Request?
    private(set) var notice: Notice?
    var onNoticeChange: (() -> Void)?
    private(set) var task: Task<Void, Never>?
    private let cancelDocumentOpen: () -> Void

    init(cancelDocumentOpen: @escaping () -> Void = {}) {
        self.cancelDocumentOpen = cancelDocumentOpen
    }

    isolated deinit { cancel() }

    @discardableResult
    func open<Value: Sendable>(notice: Notice? = nil, requiresVisibleTab: Bool = false,
                               operation: @escaping @Sendable () async throws -> Value,
                               receive: @escaping (Result<Value, Error>) -> Void) -> Task<Void, Never> {
        // A previous document can still be opening in the browser after its path read has finished.
        cancelDocumentOpen()
        let previous = task
        let changesNotice = self.notice != nil || notice != nil
        let request = Request(requiresVisibleTab: requiresVisibleTab)
        revision += 1
        self.request = request
        self.notice = notice
        let work = Task { [weak self] in
            let result: Result<Value, Error>
            do {
                try Task.checkCancellation()
                result = .success(try await operation())
            } catch { result = .failure(error) }
            guard let self, self.request === request else { return }
            self.request = nil
            self.notice = nil
            task = nil
            defer { if notice != nil { onNoticeChange?() } }
            guard !Task.isCancelled else { return }
            receive(result)
        }
        task = work
        previous?.cancel()
        if changesNotice { onNoticeChange?() }
        return work
    }

    func tabWillHide() {
        if request?.requiresVisibleTab == true { cancel() }
        else { cancelDocumentOpen() }
    }

    /// A native Cancel button belongs to the request it displayed, never a later replacement.
    @discardableResult
    func cancel(_ request: Request) -> Bool {
        guard self.request === request else { return false }
        cancel()
        return true
    }

    func cancel() {
        cancelDocumentOpen()
        let changesNotice = notice != nil
        request = nil
        notice = nil
        let work = task
        task = nil
        work?.cancel()
        if changesNotice { onNoticeChange?() }
    }
}
