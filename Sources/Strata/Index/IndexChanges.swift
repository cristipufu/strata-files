import StrataSupport

/// Each audience gets a bounded set of paths. A large batch of cache changes can invalidate
/// folder totals everywhere without waking ordinary searches, Recents or unrelated volumes.
nonisolated package struct IndexChanges: Sendable, Equatable {
    package static let pathLimit = 256
    package static let all = IndexChanges(.all)

    private var entries: Paths
    private var visible: Paths
    private var capacity: Paths

    package init() { self.init(Paths()) }

    private init(_ initial: Paths) {
        entries = initial
        visible = initial
        capacity = initial
    }

    package var hasChanges: Bool { entries.hasChanges }
    package var affectsRecents: Bool { visible.hasSubtreeChanges }
    package var affectsSearch: Bool { visible.hasChanges }
    package var affectsCapacity: Bool { capacity.hasChanges }
    package var pathsAffectingCapacity: Set<String>? { capacity.subtrees }

    package mutating func insert(_ path: @autoclosure () -> String, descendants: Bool = true,
                                 hiddenOrNoise: Bool = false, affectsCapacity: Bool = true) {
        guard needsPath(hiddenOrNoise: hiddenOrNoise, affectsCapacity: affectsCapacity) else { return }
        let path = Self.canonical(path())
        entries.insert(path, descendants: descendants)
        if !hiddenOrNoise { visible.insert(path, descendants: descendants) }
        if affectsCapacity { capacity.insert(path, descendants: true) }
    }

    private func needsPath(hiddenOrNoise: Bool, affectsCapacity: Bool) -> Bool {
        !entries.isGlobal || (!hiddenOrNoise && !visible.isGlobal) || (affectsCapacity && !capacity.isGlobal)
    }

    package mutating func formUnion(_ other: Self) {
        entries.formUnion(other.entries)
        visible.formUnion(other.visible)
        capacity.formUnion(other.capacity)
    }

    package func affects(_ path: String, includeHiddenAndNoise: Bool = true) -> Bool {
        (includeHiddenAndNoise ? entries : visible).affects(path)
    }

    /// A hidden file's size can move a visible parent across a search threshold.
    package func affectsFolderSizes(in scope: String?) -> Bool {
        scope.map(capacity.affects) ?? capacity.hasChanges
    }

    /// A subtree change includes descendants. A shallow change only reaches the folder
    /// itself and its ancestors. Nil subtrees cover all paths for this audience.
    private struct Paths: Sendable, Equatable {
        static let all = Paths(subtrees: nil)
        private(set) var subtrees: Set<String>? = []
        private var shallow: Set<String> = []

        var isGlobal: Bool { subtrees == nil }
        var hasSubtreeChanges: Bool { subtrees?.isEmpty != true }
        var hasChanges: Bool { hasSubtreeChanges || !shallow.isEmpty }

        mutating func insert(_ path: String, descendants: Bool) {
            guard !isGlobal else { return }
            if descendants {
                shallow.remove(path)
                subtrees?.insert(path)
            } else if subtrees?.contains(path) == false {
                shallow.insert(path)
            }
            if (subtrees?.count ?? 0) + shallow.count > IndexChanges.pathLimit { self = .all }
        }

        mutating func formUnion(_ other: Paths) {
            guard !isGlobal else { return }
            guard let incoming = other.subtrees else { self = .all; return }
            for path in incoming { insert(path, descendants: true) }
            for path in other.shallow { insert(path, descendants: false) }
        }

        func affects(_ path: String) -> Bool {
            guard let subtrees else { return true }
            let path = IndexChanges.canonical(path)
            if subtrees.contains(path) || shallow.contains(path) { return true }
            return subtrees.contains { changed in
                IndexChanges.hasDescendant(path, at: changed) || IndexChanges.hasDescendant(changed, at: path)
            } || shallow.contains { IndexChanges.hasDescendant(path, at: $0) }
        }
    }

    private static func canonical(_ path: String) -> String {
        let path = PathSpelling.system(path)
        return path.utf8.contains { $0 >= 0x80 } ? path.precomposedStringWithCanonicalMapping : path
    }

    private static func hasDescendant(_ ancestor: String, at path: String) -> Bool {
        if ancestor == "/" { return path.utf8.count > 1 }
        let a = ancestor.utf8, p = path.utf8
        return p.count > a.count
            && p[p.index(p.startIndex, offsetBy: a.count)] == UInt8(ascii: "/")
            && p.starts(with: a)
    }
}
