import Foundation

/// A change reserves the names it can remove or replace. A creation chooses its name later, so only another
/// creation in that folder or a change to the folder itself needs to wait.
package final class RemoteChangeScope {
    package let targets: [URL]
    private let creation: FilePathKey?
    // Menu validation normally has nothing to compare against. Index a selection only when an overlap matters.
    private lazy var paths: Set<FilePathKey> = creation == nil ? Set(targets.map(FilePathKey.init)) : []
    private lazy var ancestors = Self.ancestors(of: creation.map { [$0] } ?? paths)

    package init(items: [URL]) {
        targets = items
        creation = nil
    }

    package init(creatingIn folder: URL) {
        targets = [folder]
        creation = FilePathKey(folder)
    }

    /// Check only a path's ancestors. Two large selections need no pairwise scan.
    private static func ancestors(of paths: Set<FilePathKey>) -> Set<FilePathKey> {
        var parents: Set<FilePathKey> = []
        for path in paths {
            var name = path.spelling
            while name != "/" && !name.isEmpty {
                name = (name as NSString).deletingLastPathComponent
                if !parents.insert(FilePathKey(name)).inserted { break }
            }
        }
        return parents
    }

    package func conflicts(with other: RemoteChangeScope) -> Bool {
        if let creation { return creation == other.creation || other.covers(creation) }
        if let folder = other.creation { return covers(folder) }
        return !paths.isDisjoint(with: other.paths) || !paths.isDisjoint(with: other.ancestors) || !ancestors.isDisjoint(with: other.paths)
    }

    private func covers(_ key: FilePathKey) -> Bool {
        var path = key.spelling
        while !path.isEmpty {
            if paths.contains(FilePathKey(path)) { return true }
            if path == "/" { break }
            path = (path as NSString).deletingLastPathComponent
        }
        return false
    }

    package func includes(_ item: URL) -> Bool { covers(FilePathKey(item)) }

    package func affects(_ folder: URL) -> Bool {
        let key = FilePathKey(folder)
        return creation == key || ancestors.contains(key) || covers(key)
    }
}
