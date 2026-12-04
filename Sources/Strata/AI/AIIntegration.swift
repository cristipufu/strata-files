import AppKit

@MainActor package final class SemanticIndexing {
    package typealias Work = @Sendable (@escaping @Sendable (SemanticIndexProgress) -> Void) async -> Void
    package private(set) var progress = SemanticIndexProgress(phase: .done)
    private let schedule: LatestUpdate<SemanticIndexProgress>.Schedule
    private var task: Task<Void, Never>?
    private var retiring: Task<Void, Never>?
    private var updates: LatestUpdate<SemanticIndexProgress>?
    private var onProgress: (@MainActor @Sendable (SemanticIndexProgress) -> Void)?
    package var isRunning: Bool { task != nil }

    package init(schedule: @escaping LatestUpdate<SemanticIndexProgress>.Schedule = LatestUpdate<SemanticIndexProgress>.onMain) {
        self.schedule = schedule
    }

    isolated deinit { stop() }

    package func start(onProgress: (@MainActor @Sendable (SemanticIndexProgress) -> Void)? = nil, work: @escaping Work) {
        guard task == nil else { return }
        self.onProgress = onProgress
        let delivery = LatestUpdate<SemanticIndexProgress>(schedule: schedule) { [weak self] update in
            guard let self else { return }
            progress = update
            self.onProgress?(update)
        }
        updates = delivery
        let previous = retiring
        retiring = nil
        task = Task(priority: .utility) { [weak self] in
            // SemanticIndex admits one pass. Let the cancelled pass leave it before the replacement tries to enter.
            await previous?.value
            guard !Task.isCancelled else { return }
            await work(delivery.send)
            guard let self, updates === delivery else { return }
            task = nil
            delivery.finish()
            guard updates === delivery else { return }
            updates = nil
            self.onProgress = nil
        }
    }

    package func stop() {
        if let task { task.cancel(); retiring = task }
        task = nil
        updates?.cancel()
        updates = nil
        onProgress = nil
    }
}
