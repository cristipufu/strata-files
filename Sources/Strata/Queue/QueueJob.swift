import Foundation

/// A row in Transfers, including work that has no destination or retry.
package protocol QueueJob: AnyObject {
    var title: String { get }
    var statusText: String { get }
    /// What went wrong, for a tooltip.
    var failureSummary: String? { get }
    var symbolName: String { get }
    var state: TransferState { get }
    var fractionCompleted: Double? { get }
    /// Items that failed while the rest finished.
    var failureCount: Int { get }
    var canPause: Bool { get }
    var canResume: Bool { get }
    var canCancel: Bool { get }
    var canRetry: Bool { get }
    /// What the job made, for Show in Folder.
    var createdItems: [URL] { get }
    var revealDestination: URL? { get }
    /// Plain text available on request, released when the row is cleared.
    var details: String? { get }
    func discardDetails()
    var quitWarning: String? { get }
    /// Weights for the overall progress of everything running.
    var totalWork: Double { get }
    var completedWork: Double { get }
    func pause()
    func resume()
    func cancel()
    func retryFailed()
    /// Picks up progress; called a few times a second while the job runs.
    func sample(_ now: TimeInterval)
    /// Returns once the job has stopped running.
    func finished() async
}

extension QueueJob {
    /// A job without a byte estimate carries the same weight as a medium file.
    package var totalWork: Double { 1_000_000 }
    package var details: String? { nil }
    package func discardDetails() {}
    package var quitWarning: String? { nil }
}

/// A job the queue lists and hears from: when it changes, and when it ends.
protocol ListedJob: QueueJob {
    var onChange: ((Self) -> Void)? { get set }
    var onFinish: ((Self) -> Void)? { get set }
}

extension ArchiveJob: ListedJob {}
extension CopyFetchJob: ListedJob {
    package var revealDestination: URL? { destination }
}
extension RemoteUploadJob: ListedJob {
    package var revealDestination: URL? { destination }
}

extension TransferJob: QueueJob {
    package var revealDestination: URL? { destination }
    package var failureCount: Int { failures.count }
}

extension ArchiveJob: QueueJob {
    package var revealDestination: URL? { destination }
    package var failureSummary: String? { errorMessage }
    package var failureCount: Int { 0 }
    package var canPause: Bool { false }
    package var canResume: Bool { false }
    package var canCancel: Bool { state.isActive }
    package var canRetry: Bool { false }
    package var createdItems: [URL] { result.map { [$0] } ?? [] }
    /// Weighed by the archive's unpacked size (or as a medium file when that isn't known), like copies by theirs.
    package var totalWork: Double { weight }
    package var completedWork: Double { state.isActive ? (fractionCompleted ?? 0) * weight : weight }
    package func pause() {}
    package func resume() {}
    package func retryFailed() {}
    package func sample(_ now: TimeInterval) { sample() }
}
