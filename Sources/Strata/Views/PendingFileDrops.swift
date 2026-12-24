import AppKit

/// A pane or sidebar owns its undecided drops. Each may finish independently. Once a transfer
/// is handed off, the queue owns it and closing the receiving view leaves it running.
@MainActor final class PendingFileDrops {
    private struct Pending {
        let task: Task<Void, Never>
        let deliver: (FileDrop.Transfer) -> Void
    }

    private var pending: [UUID: Pending] = [:]

    isolated deinit { cancel() }

    func accept(_ urls: [URL], into target: URL, info: NSDraggingInfo, copies: CopyProviders,
                then deliver: @escaping (FileDrop.Transfer) -> Void) {
        let request = FileDrop(urls, into: target, info: info, copies: copies)
        accept(request, using: DragFacts.of(info), then: deliver)
    }

    @discardableResult
    func accept(_ request: FileDrop, using facts: DragFacts,
                then deliver: @escaping (FileDrop.Transfer) -> Void) -> Task<Void, Never> {
        let id = UUID()
        let task = Task { [weak self] in
            let transfer = await request.prepare(using: facts)
            guard let entry = self?.pending.removeValue(forKey: id), let transfer else { return }
            entry.deliver(transfer)
        }
        pending[id] = Pending(task: task, deliver: deliver)
        return task
    }

    func cancel() {
        let tasks = pending.values.map(\.task)
        pending.removeAll()
        for task in tasks { task.cancel() }
    }

    func settled() async {
        for task in pending.values.map(\.task) { await task.value }
    }
}
