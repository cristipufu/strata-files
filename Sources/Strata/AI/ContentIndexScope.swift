import Foundation
import Synchronization

/// One immutable policy per operation. A settings change invalidates work already suspended in extraction or ranking.
package nonisolated final class ContentIndexScope: Sendable {
    package struct Snapshot: Sendable {
        let version = UUID()
        let enabled: Bool
        let roots: [URL]
        let excluded: IndexExcludedFolders

        func root(for path: String) -> URL? {
            guard enabled, !excluded.covers(path) else { return nil }
            return roots.first { Self.contains(path, in: $0.path) }
        }

        static func contains(_ path: String, in folder: String) -> Bool {
            path == folder || path.hasPrefix(folder == "/" ? "/" : folder + "/")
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

    var current: Snapshot { state.withLock { $0 } }
    func accepts(_ policy: Snapshot) -> Bool { state.withLock { $0.version == policy.version && $0.enabled } }
}
