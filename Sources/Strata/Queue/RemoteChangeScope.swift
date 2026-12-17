import Foundation

/// A change reserves the names it can remove or replace. A creation chooses its name later, so only another
/// creation in that folder or a change to the folder itself needs to wait.
package final class RemoteChangeScope {
    /// A batch prepares this index off the main thread, before the queue or a footer needs to compare paths.
    package nonisolated struct Items: Sendable {
        package let urls: [URL]
        fileprivate let paths: Set<FilePathKey>
        fileprivate let ancestors: Set<FilePathKey>

        package init(_ urls: [URL]) {
            self.urls = urls
            paths = Set(urls.map(FilePathKey.init))
            ancestors = Self.ancestors(of: paths)
        }

        /// Shared ancestors only need one walk up the tree.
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
    }

    package let targets: [URL]
    private let creation: FilePathKey?
    // Menu validation normally has nothing to compare against. Index a selection only when an overlap matters.
    private lazy var index = Items(targets)

    package init(items: [URL]) {
        targets = items
        creation = nil
    }

    convenience init(_ items: Items) {
        self.init(items: items.urls)
        index = items
    }

    package init(creatingIn folder: URL) {
        targets = [folder]
        creation = FilePathKey(folder)
    }

    package func conflicts(with other: RemoteChangeScope) -> Bool {
        if let creation { return creation == other.creation || other.covers(creation) }
        if let folder = other.creation { return covers(folder) }
        return !index.paths.isDisjoint(with: other.index.paths)
            || !index.paths.isDisjoint(with: other.index.ancestors)
            || !index.ancestors.isDisjoint(with: other.index.paths)
    }

    private func covers(_ key: FilePathKey) -> Bool {
        guard creation == nil else { return false }
        var path = key.spelling
        while !path.isEmpty {
            if index.paths.contains(FilePathKey(path)) { return true }
            if path == "/" { break }
            path = (path as NSString).deletingLastPathComponent
        }
        return false
    }

    package func includes(_ item: URL) -> Bool { covers(FilePathKey(item)) }

    package func affects(_ folder: URL) -> Bool {
        let key = FilePathKey(folder)
        return creation == key || index.ancestors.contains(key) || covers(key)
    }
}
