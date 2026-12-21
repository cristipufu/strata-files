import Foundation
import StrataSupport

/// The subscription owns every publication, including repeated publications of the same progress object.
@MainActor final class ProgressFeed {
    typealias End = @MainActor @Sendable () -> Void
    typealias Handler = @MainActor @Sendable (Progress) -> End
    typealias Subscribe = @MainActor (URL, @escaping Handler) -> @MainActor () -> Void

    static let inactive: Subscribe = { _, _ in {} }
    static let system: Subscribe = { url, handler in
        // Foundation delivers both publication and removal on the main thread. KVO can arrive on any thread.
        let subscriber = Progress.addSubscriber(forFileURL: url) { progress in
            let end = MainActor.assumeIsolated { handler(progress) }
            return { MainActor.assumeIsolated { end() } }
        }
        return { Progress.removeSubscriber(subscriber) }
    }

    private struct Publication {
        let progress: Progress
        let observations: [NSKeyValueObservation]
    }

    private var published: [UUID: Publication] = [:]
    private var unsubscribe: (@MainActor () -> Void)?

    init(_ url: URL, subscribe: Subscribe, updates: LatestUpdate<Void>) {
        unsubscribe = subscribe(url) { [weak self] progress in
            guard let self else { return {} }
            let id = UUID()
            published[id] = Publication(progress: progress, observations: Self.observe(progress, updates: updates))
            updates.send(())
            return { [weak self] in
                guard self?.published.removeValue(forKey: id) != nil else { return }
                updates.send(())
            }
        }
    }

    isolated deinit { unsubscribe?() }

    func forEach(_ visit: (UUID, Progress) -> Void) {
        for (id, publication) in published { visit(id, publication.progress) }
    }

    private nonisolated static func observe(_ progress: Progress, updates: LatestUpdate<Void>) -> [NSKeyValueObservation] {
        [
            progress.observe(\.fractionCompleted) { _, _ in updates.send(()) },
            progress.observe(\.totalUnitCount) { _, _ in updates.send(()) },
            // Changes to the URL and operation update dependent properties, not the userInfo reference.
            // Observe the signal without requesting or formatting the description.
            progress.observe(\.localizedDescription) { _, _ in updates.send(()) },
            progress.observe(\.isCancelled) { _, _ in updates.send(()) },
        ]
    }
}
