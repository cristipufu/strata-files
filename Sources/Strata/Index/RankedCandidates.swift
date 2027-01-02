/// Each worker retains only its best rows, while counting every match.
package nonisolated struct RankedCandidates<Score: Comparable, Value> {
    package typealias Item = (id: Int32, score: Score, value: Value)
    private(set) var items: [Item] = []
    private(set) var total = 0
    private let limit: Int

    package init(limit: Int) { self.limit = limit }

    package func best() -> [Item] {
        items.sorted { Self.worse($1, than: $0) }
    }

    static func worse(_ a: Item, than b: Item) -> Bool {
        worse(a, thanID: b.id, score: b.score)
    }

    private static func worse(_ item: Item, thanID id: Int32, score: Score) -> Bool {
        item.score != score ? item.score < score : item.id > id
    }

    /// Only construct the value if it enters the heap.
    package mutating func add(id: Int32, score: Score, value: @autoclosure () -> Value) {
        total += 1
        guard limit > 0 else { return }
        if items.count < limit {
            let item = (id, score, value())
            items.append(item)
            var child = items.count - 1
            while child > 0 {
                let parent = (child - 1) / 2
                guard Self.worse(items[child], than: items[parent]) else { break }
                items.swapAt(child, parent)
                child = parent
            }
        } else if Self.worse(items[0], thanID: id, score: score) {
            items[0] = (id, score, value())
            var parent = 0
            while parent * 2 + 1 < items.count {
                var child = parent * 2 + 1
                if child + 1 < items.count, Self.worse(items[child + 1], than: items[child]) { child += 1 }
                guard Self.worse(items[child], than: items[parent]) else { break }
                items.swapAt(child, parent)
                parent = child
            }
        }
    }
}
