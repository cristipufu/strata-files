import Foundation

/// A server change runs once. Stopping leaves acknowledged changes in place, with no automatic retry or Undo.
package final class RemoteChangeJob: ListedJob {
    package let title: String
    package let kind: RemoteChange.Kind
    package private(set) var scope: RemoteChangeScope?
    package private(set) var state: TransferState = .queued
    package private(set) var failureSummary: String?
    package private(set) var onlyRefreshFailed = false
    package private(set) var createdItems: [URL] = []
    package var onChange: ((RemoteChangeJob) -> Void)?
    package var onFinish: ((RemoteChangeJob) -> Void)?
    private let allowsStop: Bool
    private let progress = RemoteChangeProgress()
    package private(set) var snapshot = RemoteChangeProgress.Snapshot()
    private var work: ((RemoteChangeProgress) async throws -> [URL])?
    private var task: Task<Void, Never>?
    private let waiters = Waiters()

    package init(_ change: RemoteChange, server: RemoteServer, files: RemoteFiles) {
        scope = change.scope
        kind = change.kind
        allowsStop = change.allowsStop
        title = change.label + " · " + server.name
        let selected = files.copies.nameSnapshot
        work = { try await change.perform(files, server, $0, selected) }
    }

    func start(on queue: TransferQueue) {
        guard state == .queued, let work else { return }
        self.work = nil
        state = .running
        task = Task {
            defer { withExtendedLifetime(queue) {} }
            do {
                try progress.checkCancellation()
                createdItems = try await work(progress)
                if let failure = progress.snapshot.refreshFailure {
                    let advice = String(localized: "The server confirmed the change. Reload the folder to see the result.")
                    onlyRefreshFailed = true
                    finish(.failed, message: advice + "\n" + failure)
                } else {
                    finish(.finished)
                }
            } catch is CancellationError {
                finish(.cancelled)
            } catch {
                finish(.failed, message: RemoteFiles.message(for: error))
            }
        }
        onChange?(self)
    }

    package func cancel() {
        guard state.isActive, !snapshot.stopRequested else { return }
        if state == .queued { return finish(.cancelled) }
        progress.stop()
        snapshot = progress.snapshot
        onChange?(self)
    }

    package func finished() async {
        if state.isActive { await waiters.waitForRelease() }
    }

    private func finish(_ outcome: TransferState, message: String? = nil) {
        guard state.isActive else { return }
        snapshot = progress.snapshot
        failureSummary = message
        state = outcome
        task = nil
        work = nil
        let changed = onChange, finished = onFinish
        onChange = nil
        onFinish = nil
        changed?(self)
        finished?(self)
        scope = nil
        waiters.release()
    }

    package func sample(_ now: TimeInterval) {
        if state.isActive { snapshot = progress.snapshot }
    }

    /// A request stopped during its initial checks has no stale folder or selection to retire.
    package var affectedScope: RemoteChangeScope? { snapshot.phase == .refreshing ? scope : nil }

    package var canCancel: Bool {
        allowsStop && state.isActive && !snapshot.stopRequested && snapshot.phase != .refreshing
    }

    package var quitWarning: String? {
        String(localized: "Quitting stops further work. Changes already sent to the server can’t be undone.")
    }

    private var itemProgress: String? {
        guard let total = snapshot.total, total > 1 else { return nil }
        return String(localized: "\(snapshot.confirmed.formatted()) of \(total) items", comment: "plural")
    }

    private var confirmedCount: String? {
        if kind == .delete, snapshot.confirmed > 0 {
            return String(localized: "\(snapshot.confirmed) deleted", comment: "plural")
        }
        return kind == .move ? itemProgress : nil
    }

    package var statusText: String {
        let status: String
        switch state {
        case .queued, .scanning, .running, .paused:
            if snapshot.phase == .refreshing { status = String(localized: "Refreshing folder…") }
            else if snapshot.stopRequested { status = String(localized: "Stopping…") }
            else if snapshot.phase == .checking { status = String(localized: "Checking…") }
            else { return itemProgress ?? confirmedCount ?? String(localized: "Working…") }
        case .finished:
            if kind == .newFolder || kind == .newFile, let item = createdItems.first {
                return String(localized: "Done · \(item.lastPathComponent)")
            }
            status = String(localized: "Done")
        case .failed: status = failureSummary ?? String(localized: "Failed")
        case .cancelled: status = String(localized: "Stopped")
        }
        return [confirmedCount, status].compactMap { $0 }.joined(separator: " · ")
    }

    private var confirmedFraction: Double? {
        guard let total = snapshot.total, total > 1 else { return nil }
        return Double(snapshot.confirmed) / Double(total)
    }

    package var fractionCompleted: Double? {
        if state == .finished { return 1 }
        return state.isActive && snapshot.phase == .changing ? confirmedFraction : nil
    }

    package var symbolName: String { kind.symbol }
    package var failureCount: Int { 0 }
    package var canPause: Bool { false }
    package var canResume: Bool { false }
    package var canRetry: Bool { false }
    package var revealDestination: URL? { nil }
    // Refreshing is indeterminate in the row, but the overall ring should keep the work already confirmed.
    package var completedWork: Double { state.isActive ? (confirmedFraction ?? 0) * totalWork : totalWork }
    package func pause() {}
    package func resume() {}
    package func retryFailed() {}
}
