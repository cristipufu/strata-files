import Foundation

/// A change reserves the names it can remove or replace. A creation chooses its name later, so only another
/// creation in that folder or a change to the folder itself needs to wait.
package struct RemoteChangeScope {
    package let targets: [URL]
    private let paths: Set<FilePathKey>
    private let creation: FilePathKey?
    private let ancestors: Set<FilePathKey>

    package init(items: [URL]) {
        targets = items
        paths = Set(items.map(FilePathKey.init))
        creation = nil
        ancestors = Self.ancestors(of: paths)
    }

    package init(creatingIn folder: URL) {
        targets = [folder]
        paths = []
        creation = FilePathKey(folder)
        ancestors = Self.ancestors(of: [FilePathKey(folder)])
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

    package func conflicts(with other: Self) -> Bool {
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
