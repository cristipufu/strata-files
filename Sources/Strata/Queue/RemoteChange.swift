import Foundation

/// The queue advertises and reserves the same paths the operation will send to the captured server.
package struct RemoteChange {
    package enum Kind {
        case delete, newFolder, newFile, rename, move

        var symbol: String {
            switch self {
            case .delete: "trash"
            case .newFolder: "folder.badge.plus"
            case .newFile: "doc.badge.plus"
            case .rename: "pencil"
            case .move: "folder.badge.arrow.forward"
            }
        }
    }

    let kind: Kind
    let label: String
    package let scope: RemoteChangeScope
    let allowsStop: Bool
    let perform: @Sendable (RemoteFiles, RemoteServer, RemoteChangeProgress, RemoteNameSnapshot) async throws -> [URL]

    package static func delete(_ items: RemoteChangeScope.Items, paths: [FilePathKey]) -> Self {
        let urls = items.urls
        let subject = urls.count == 1 ? "“\(urls[0].lastPathComponent)”" : String(localized: "\(urls.count) items", comment: "plural")
        let label = String(localized: "Deleting \(subject)", comment: "A quoted item name or number of selected items on a server")
        return Self(kind: .delete, label: label, scope: .init(items), allowsStop: true) { files, server, progress, _ in
            try await files.delete(urls, expected: [server.id: server], confirmedPaths: paths, progress: progress)
            return []
        }
    }

    package static func newFolder(in folder: URL) -> Self {
        Self(kind: .newFolder, label: String(localized: "New Folder"), scope: .init(creatingIn: folder), allowsStop: false) { files, server, progress, selected in
            let name = try await RemoteItemName.folder.available(in: folder)
            return [try await files.makeFolder(named: name, in: folder, expected: server, selected: selected, progress: progress)]
        }
    }

    package static func newFile(in folder: URL, name: RemoteItemName) -> Self {
        Self(kind: .newFile, label: String(localized: "New File"), scope: .init(creatingIn: folder), allowsStop: false) { files, server, progress, selected in
            let available = try await name.available(in: folder)
            return [try await files.makeFile(named: available, in: folder, expected: server, selected: selected, progress: progress)]
        }
    }

    package static func rename(_ url: URL, to name: String) -> Self {
        let destination = url.deletingLastPathComponent().appending(path: name)
        let scope = RemoteChangeScope(items: [url, destination])
        return Self(kind: .rename, label: String(localized: "Rename to “\(name)”"), scope: scope, allowsStop: false) { files, server, progress, selected in
            [try await files.rename(url, to: name, expected: server, selected: selected, progress: progress)]
        }
    }

    package static func move(_ urls: [URL], into folder: URL, destination: String) -> Self {
        let label = urls.count == 1
            ? String(localized: "Moving “\(urls[0].lastPathComponent)” to \(destination)")
            : String(localized: "Moving \(urls.count) items to \(destination)", comment: "plural")
        let scope = RemoteChangeScope(items: urls + urls.map { folder.appending(path: $0.lastPathComponent) })
        return Self(kind: .move, label: label, scope: scope, allowsStop: urls.count > 1) { files, server, progress, selected in
            try await files.move(urls, into: folder, expected: server, selected: selected, progress: progress)
        }
    }
}

/// Pick a familiar initial name from the copy. The server still has the final say on collisions.
package nonisolated enum RemoteItemName: Sendable {
    case file(extension: String)
    case folder

    @concurrent package func available(in folder: URL) async throws -> String {
        let existing = Set(try FileManager.default.contentsOfDirectory(atPath: folder.path).map { $0.lowercased() })
        let stem: String, ext: String
        switch self {
        case .file(let suffix):
            stem = FileOps.newFileName(extension: "")
            ext = suffix
        case .folder:
            stem = FileOps.nameText(String(localized: "untitled folder", comment: "Name of a new folder, as Finder names it"), english: "untitled folder")
            ext = ""
        }
        var name = FileOps.newFileName(extension: ext, stem: stem)
        var number = 2
        while existing.contains(name.lowercased()) {
            name = FileOps.newFileName(extension: ext, stem: "\(stem) \(number)")
            number += 1
        }
        return name
    }
}
