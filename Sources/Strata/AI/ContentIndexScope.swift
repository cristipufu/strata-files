import Foundation
import Synchronization

/// One immutable policy per operation. A settings change invalidates work already suspended in extraction or ranking.
package nonisolated final class ContentIndexScope: Sendable {
    /// Prefixes are shared by every document checked for one root or one search.
    struct Folder: Sendable {
        let path: String
        private let prefix: String

        init(_ path: String) {
            self.path = path
            prefix = path == "/" ? "/" : path + "/"
        }

        func contains(_ candidate: String) -> Bool {
            candidate == path || candidate.hasPrefix(prefix)
        }
    }

    package struct Snapshot: Sendable {
        let version = UUID()
        let enabled: Bool
        let roots: [URL]
        let excluded: IndexExcludedFolders
        private let folders: [Folder]

        init(enabled: Bool, roots: [URL], excluded: IndexExcludedFolders) {
            self.enabled = enabled
            self.roots = roots
            self.excluded = excluded
            folders = roots.map { Folder($0.path) }
        }

        func root(for path: String) -> URL? {
            guard enabled, !excluded.covers(path), let index = folders.firstIndex(where: { $0.contains(path) }) else { return nil }
            return roots[index]
        }

        func intersects(_ folder: String) -> Bool {
            guard enabled, !excluded.covers(folder) else { return false }
            let scope = Folder(folder)
            return folders.contains { $0.contains(folder) || scope.contains($0.path) }
        }
    }

    private let state: Mutex<Snapshot>
    init(roots: [URL]) {
        state = Mutex(Snapshot(enabled: true, roots: roots.map(\.lexicallyStandardized), excluded: []))
    }

    @discardableResult package func configure(enabled: Bool, roots: [URL], excluding paths: [String]) -> Bool {
        let roots = roots.map(\.lexicallyStandardized)
        let excluded = IndexExcludedFolders(paths.map(PathSpelling.short))
        return state.withLock {
            if $0.enabled != enabled || $0.roots != roots || $0.excluded.paths != excluded.paths {
                $0 = Snapshot(enabled: enabled, roots: roots, excluded: excluded)
                return true
            }
            return false
        }
    }

    package func searches(in folder: URL?) -> Bool {
        let policy = current
        guard let folder else { return policy.enabled && !policy.roots.isEmpty }
        return policy.intersects(PathSpelling.short(folder))
    }

    var current: Snapshot { state.withLock { $0 } }
    func accepts(_ policy: Snapshot) -> Bool { state.withLock { $0.version == policy.version && $0.enabled } }
}
