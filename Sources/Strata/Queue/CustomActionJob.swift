import Foundation
import StrataActions

/// A one-shot external action. The queue retains its bounded report, never a replayable command.
package final class CustomActionJob: ListedJob {
    package let title: String
    package let symbolName: String
    package private(set) var state: TransferState = .queued
    package private(set) var failureSummary: String?
    package private(set) var details: String?
    package var onChange: ((CustomActionJob) -> Void)?
    package var onFinish: ((CustomActionJob) -> Void)?
    private let waiters = Waiters()
    private var task: Task<Void, Never>?
    private var work: (@Sendable () async throws -> ActionReport)?

    package init(name: String, symbol: String, invocation: ActionInvocation, runner: ActionRunner) {
        title = name + " · " + String(localized: "\(invocation.count) items", comment: "plural")
        symbolName = symbol
        work = { try await runner.run(invocation) }
    }

    func start(on queue: TransferQueue) {
        guard state == .queued, let work else { return }
        self.work = nil
        state = .running
        task = Task {
            defer { withExtendedLifetime(queue) {} }
            do {
                try Task.checkCancellation()
                let result = try await work()
                try Task.checkCancellation()
                details = result.details
                finish(result.failure == nil ? .finished : .failed, error: result.failure)
            } catch is CancellationError {
                finish(.cancelled)
            } catch {
                if Task.isCancelled { finish(.cancelled) }
                else { finish(.failed, error: error as? ActionError ?? .failed) }
            }
        }
        // A queue observer can stop the job immediately, before the task has run.
        onChange?(self)
    }

    package func cancel() {
        if state == .queued { finish(.cancelled) }
        else { task?.cancel() }
    }

    package func finished() async {
        if state.isActive { await waiters.waitForRelease() }
    }

    package func discardDetails() { details = nil }

    package var quitWarning: String? {
        String(localized: "Quitting stops active jobs. Custom actions may continue elsewhere and their changes can’t be undone.")
    }

    private func finish(_ outcome: TransferState, error: ActionError? = nil) {
        guard state.isActive else { return }
        state = outcome
        failureSummary = error?.localizedDescription
        task = nil
        work = nil
        let changed = onChange, finished = onFinish
        onChange = nil
        onFinish = nil
        changed?(self)
        finished?(self)
        waiters.release()
    }

    package var statusText: String {
        switch state {
        case .queued, .scanning, .running, .paused: String(localized: "Working…")
        case .finished: String(localized: "Done")
        case .failed: failureSummary ?? String(localized: "Failed")
        case .cancelled: String(localized: "Stopped")
        }
    }

    package var fractionCompleted: Double? { state == .finished ? 1 : nil }
    package var failureCount: Int { 0 }
    package var canPause: Bool { false }
    package var canResume: Bool { false }
    package var canCancel: Bool { state.isActive }
    package var canRetry: Bool { false }
    package var createdItems: [URL] { [] }
    package var revealDestination: URL? { nil }
    package var totalWork: Double { 1_000_000 }
    package var completedWork: Double { state.isActive ? 0 : totalWork }
    package func pause() {}
    package func resume() {}
    package func retryFailed() {}
    package func sample(_ now: TimeInterval) {}
}
