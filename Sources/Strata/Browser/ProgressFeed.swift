import Foundation

/// The progress macOS publishes for one file or folder, for as long as this is kept.
@MainActor final class ProgressFeed {
    typealias Handler = @Sendable (Progress) -> (@Sendable () -> Void)?
    /// Returns what ends the subscription.
    typealias Subscribe = @MainActor (URL, @escaping Handler) -> () -> Void

    static let system: Subscribe = { url, handler in
        let subscriber = Progress.addSubscriber(forFileURL: url, withPublishingHandler: handler)
        return { Progress.removeSubscriber(subscriber) }
    }

    private var published: [ObjectIdentifier: (progress: Progress, observation: NSKeyValueObservation)] = [:]
    private var unsubscribe: (() -> Void)?
    private let changed: () -> Void
    var progresses: [Progress] { published.values.map(\.progress) }

    init(_ url: URL, subscribe: Subscribe, changed: @escaping () -> Void) {
        self.changed = changed
        unsubscribe = subscribe(url) { [weak self] progress in
            Task { @MainActor in self?.add(progress) }
            return { Task { @MainActor in self?.remove(progress) } }
        }
    }

    isolated deinit { unsubscribe?() }

    private func add(_ progress: Progress) {
        let observation = progress.observe(\.fractionCompleted) { [weak self] _, _ in
            Task { @MainActor in self?.changed() }
        }
        published[ObjectIdentifier(progress)] = (progress, observation)
        changed()
    }

    private func remove(_ progress: Progress) {
        guard published.removeValue(forKey: ObjectIdentifier(progress)) != nil else { return }
        changed()
    }
}
