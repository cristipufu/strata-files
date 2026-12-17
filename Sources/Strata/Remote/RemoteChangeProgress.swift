import Foundation
import Synchronization

/// Workers publish acknowledgements here. Transfers samples a single snapshot, even for large trees.
package nonisolated final class RemoteChangeProgress: Sendable {
    package struct Snapshot: Sendable, Equatable {
        package enum Phase: Sendable { case checking, changing, refreshing }

        package init() {}

        package fileprivate(set) var phase: Phase = .checking
        package fileprivate(set) var confirmed = 0
        package fileprivate(set) var total: Int?
        package fileprivate(set) var stopRequested = false
        package fileprivate(set) var refreshFailure: String?
    }

    private struct State {
        var snapshot = Snapshot()
        var lastRoot = true
    }

    private let state = Mutex(State())

    package init() {}

    package var snapshot: Snapshot { state.withLock { $0.snapshot } }

    /// A request already sent may have succeeded. Wait for its reply and stop before sending the next one.
    package func stop() { state.withLock { $0.snapshot.stopRequested = true } }

    package func checkCancellation() throws {
        try Task.checkCancellation()
        if state.withLock({ $0.snapshot.stopRequested }) { throw CancellationError() }
    }

    func checkingRemoval(lastRoot: Bool) {
        state.withLock {
            $0.lastRoot = lastRoot
            $0.snapshot.phase = .checking
        }
    }

    /// A provider may know the size of one tree before it knows the size of the whole selection.
    func changing(count: Int? = nil) {
        state.withLock { state in
            state.snapshot.phase = .changing
            if state.lastRoot, let count {
                state.snapshot.total = state.snapshot.confirmed + count
            }
        }
    }

    func confirmed() { state.withLock { $0.snapshot.confirmed += 1 } }

    func refreshing() { state.withLock { $0.snapshot.phase = .refreshing } }

    func refreshFailed(_ error: Error) {
        let message = RemoteFiles.message(for: error)
        state.withLock { $0.snapshot.refreshFailure = message }
    }
}
