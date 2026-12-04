import AppKit

/// A snapshot of Git paths, including deleted files. Folder identity is independent of a file at the same path.
nonisolated struct GitChangesTree: Sendable {
    final class Node: NSObject, Sendable {
        enum Content: Sendable { case file(GitPathStatus), folder(deferred: GitPathStatus?), message }
        let path: String
        let title: String
        let scope: String
        let content: Content

        init(_ content: Content, path: String, title: String, scope: String) {
            self.scope = scope
            self.content = content
            self.path = path
            self.title = GitDiffText.visible(title)
        }
    }

    private struct Directory {
        var folders: [String] = []
        var files: [Node] = []
        var deferred: GitPathStatus?
    }

    private(set) var rootLabelWidth: CGFloat = 0
    private var childLabelWidths: [String: CGFloat] = [:]
    private(set) var roots: [Node] = []
    private(set) var files: [String: Node] = [:]
    private var folders: [String: Node] = [:]
    private var children: [String: [Node]] = [:]
    private(set) var firstFile: Node?

    func children(of node: Node) -> [Node] { children[node.path] ?? [] }

    func childLabelWidth(of node: Node) -> CGFloat { childLabelWidths[node.path] ?? 0 }

    func folder(at path: String) -> Node? { folders[path] }

    /// A directory can contain tracked deletions as well as newly discovered untracked files.
    @concurrent func expanding(_ folder: Node, with untracked: [GitPathStatus]) async -> Self {
        var entries = untracked
        var pending = children(of: folder)
        while let node = pending.popLast() {
            guard !Task.isCancelled else { return Self() }
            switch node.content {
            case .file(let entry) where entry.kind != .untracked: entries.append(entry)
            case .folder: pending.append(contentsOf: children(of: node))
            default: break
            }
        }
        return await Self.build(entries, below: folder.path)
    }

    func ancestors(of path: String) -> [Node] {
        var path = Self.parent(of: path)
        var ancestors: [Node] = []
        while !path.isEmpty {
            if let node = folders[path] { ancestors.append(node) }
            path = Self.parent(of: path)
        }
        return ancestors.reversed()
    }

    private static func parent(of path: String) -> String {
        path.lastIndex(of: "/").map { String(path[..<$0]) } ?? ""
    }

    @concurrent static func build(_ entries: [GitPathStatus], below base: String, selecting pathToSelect: String? = nil) async -> Self {
        var directories: [String: Directory] = [base: Directory()]
        var tree = Self()
        func ensureDirectory(_ path: String) {
            var next = path
            while directories[next] == nil {
                directories[next] = Directory()
                next = Self.parent(of: next)
            }
        }
        for entry in entries {
            guard !Task.isCancelled else { return Self() }
            let path = entry.path
            guard !path.isEmpty, base.isEmpty || path.hasPrefix(base + "/") else { continue }
            let parent = Self.parent(of: path)
            ensureDirectory(entry.isDirectory ? path : parent)
            if entry.isDirectory {
                directories[path]?.deferred = entry
            } else if tree.files[path] == nil {
                let name = path.split(separator: "/").last.map(String.init) ?? path
                let node = Node(.file(entry), path: path, title: name, scope: base)
                tree.files[path] = node
                directories[parent]?.files.append(node)
                if tree.firstFile == nil { tree.firstFile = node }
            }
        }
        // Each directory contributes exactly one edge, irrespective of entry or enumeration order.
        let paths = Array(directories.keys)
        for path in paths where path != base { directories[Self.parent(of: path)]?.folders.append(path) }
        var pending = [base]
        while let parent = pending.popLast(), let directory = directories[parent] {
            guard !Task.isCancelled else { return Self() }
            let folderNodes = directory.folders.map { path in
                var end = path
                while let child = directories[end], child.deferred == nil, child.files.isEmpty,
                      child.folders.count == 1, let only = child.folders.first { end = only }
                let title = parent.isEmpty ? end : String(end.dropFirst(parent.count + 1))
                let node = Node(.folder(deferred: directories[end]?.deferred), path: end, title: title, scope: base)
                tree.folders[end] = node
                pending.append(end)
                return node
            }
            func precedes(_ a: Node, _ b: Node) -> Bool { a.title.localizedStandardCompare(b.title) == .orderedAscending }
            let items = folderNodes.sorted(by: precedes) + directory.files.sorted(by: precedes)
            let width = items.reduce(CGFloat.zero) { max($0, GitTreeLabel.width(of: $1.title)) }
            if parent == base {
                tree.roots = items
                tree.rootLabelWidth = width
            } else {
                tree.children[parent] = items
                tree.childLabelWidths[parent] = width
            }
        }
        if let pathToSelect, let file = tree.files[pathToSelect] { tree.firstFile = file }
        return tree
    }
}

/// Match the native row font when measuring groups on the tree-building worker.
nonisolated enum GitTreeLabel {
    static var font: NSFont { .systemFont(ofSize: 12) }

    static func width(of title: String) -> CGFloat {
        ceil((title as NSString).size(withAttributes: [.font: font]).width)
    }
}
