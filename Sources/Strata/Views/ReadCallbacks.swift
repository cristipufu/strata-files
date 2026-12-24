/// One coalesced read can serve several cells. A reply is still cancellable while another cell is
/// handling its own. New requests made by a callback must never receive the result being delivered.
@MainActor final class ReadCallbacks<Key: Hashable, Value> {
    private struct Observer {
        let receive: (Value) -> Void
        let finished: (() -> Void)?
    }

    private var waiting: [Key: [Int: Observer]] = [:]

    func add(_ id: Int, for key: Key, finished: (() -> Void)? = nil, receive: @escaping (Value) -> Void) {
        waiting[key, default: [:]][id] = Observer(receive: receive, finished: finished)
    }

    /// True only when this ticket was the last interested caller.
    func cancel(_ id: Int, for key: Key) -> Bool {
        guard remove(id, for: key) != nil else { return false }
        return waiting[key] == nil
    }

    /// Capture every affected size before a completion can enqueue another read for the same file.
    func invalidate(_ keys: Set<Key>) {
        let groups = keys.map { ($0, tickets(for: $0)) }
        for (key, tickets) in groups { finish(key, tickets: tickets, with: nil) }
    }

    func finish(_ key: Key, with value: Value?) {
        finish(key, tickets: tickets(for: key), with: value)
    }

    private func tickets(for key: Key) -> [Int] {
        waiting[key].map { Array($0.keys) } ?? []
    }

    private func finish(_ key: Key, tickets: [Int], with value: Value?) {
        for id in tickets {
            // A previous callback may have cancelled this ticket or invalidated the entire read.
            guard let observer = remove(id, for: key) else { continue }
            if let value { observer.receive(value) }
            observer.finished?()
        }
    }

    private func remove(_ id: Int, for key: Key) -> Observer? {
        let observer = waiting[key]?.removeValue(forKey: id)
        if waiting[key]?.isEmpty == true { waiting[key] = nil }
        return observer
    }
}
