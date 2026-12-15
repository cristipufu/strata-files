import Foundation
import StrataFiles

/// The concrete paths supplied by a view. Only a genuine background hit supplies a folder in place of a selection.
package nonisolated struct ActionSelection: Sendable {
    private enum Kind: Sendable, Equatable {
        case folder
        case file(String?)

        init(name: String, isFolder: Bool) {
            if isFolder { self = .folder; return }
            guard let dot = name.lastIndex(of: "."), dot != name.startIndex, name.index(after: dot) != name.endIndex else {
                self = .file(nil)
                return
            }
            self = .file(name[name.index(after: dot)...].lowercased())
        }

        func matches(_ action: CustomAction) -> Bool {
            switch self {
            case .folder: action.scope != .files
            case .file(let suffix):
                action.scope != .folders && (action.extensions.isEmpty || suffix.map(action.extensions.contains) == true)
            }
        }
    }

    package struct Receipt: Sendable, Equatable {
        let item: FileIdentity
        let parent: FileIdentity
    }

    package let paths: [String]
    package let background: Bool
    package let needsLookup: Bool
    private let kinds: [Kind]
    private let copies: CopyProviders

    package init?(entries: [FileEntry], backgroundFolder: URL?, copies: CopyProviders) {
        self.copies = copies
        guard entries.count <= CustomAction.maximumItems else { return nil }
        if let folder = backgroundFolder {
            guard entries.isEmpty, Self.allowed(folder, copies: copies) else { return nil }
            background = true
            needsLookup = false
            paths = [folder.path]
            kinds = [.folder]
        } else {
            guard !entries.isEmpty, entries.allSatisfy({ entry in
                !entry.isVolume && !entry.isPackage && !entry.isSymlink && !entry.isAlias
                    && (entry.isFolder || entry.isRegular || !entry.isListed) && Self.allowed(entry.url, copies: copies)
            }) else { return nil }
            background = false
            needsLookup = entries.contains { !$0.isListed }
            paths = entries.map(\.url.path)
            kinds = entries.map { Kind(name: $0.name, isFolder: $0.isFolder) }
        }
    }

    package func matches(_ action: CustomAction) -> Bool {
        action.enabled && (!background || action.onBackground) && kinds.allSatisfy { $0.matches(action) }
    }

    private static func allowed(_ url: URL, copies: CopyProviders) -> Bool {
        guard CustomAction.validLocalURL(url),
              !Trash.isTrash(url), !Trash.isInTrash(url), !ReadOnlyCopies.contains(url, copies: copies) else { return false }
        let key = FilePathKey(url)
        return !FilePathKey(copies.promisedDrops.root).contains(key) && !FilePathKey(copies.previewRoot).contains(key)
    }

    /// Check every input, holding only the current descriptor. Never list a folder or materialize a placeholder.
    package func verify() async throws -> [Receipt] {
        let result = await OwnThread.runUnlessCancelled(checking: { cancelled in
            Result {
                try DatalessFile.withoutMaterializing {
                    try zip(paths, kinds).map { path, kind in
                        if cancelled() { throw CancellationError() }
                        let url = URL(filePath: path, directoryHint: kind == .folder ? .isDirectory : .notDirectory)
                        guard Self.allowed(url, copies: copies), let receipt = try? Self.verify(url, kind: kind) else {
                            throw ActionError.input(path)
                        }
                        return receipt
                    }
                }
            }
        })
        guard let result else { throw CancellationError() }
        return try result.get()
    }

    private static func verify(_ url: URL, kind: Kind) throws -> Receipt {
        let file = try ChosenFile(url, resolveParent: false)
        return try file.withParent { parent, _, info in
            var folder = stat(), disk = statfs()
            guard fstat(parent, &folder) == 0, info.st_dev == folder.st_dev,
                  fstatfs(parent, &disk) == 0, disk.f_flags & UInt32(MNT_LOCAL) != 0,
                  !DatalessFile.isDataless(info), info.st_mode & S_IFMT == (kind == .folder ? S_IFDIR : S_IFREG) else {
                throw ActionError.selection
            }
            let facts = try url.resourceValues(forKeys: [.nameKey, .isVolumeKey, .isPackageKey, .isAliasFileKey, .isSymbolicLinkKey])
            guard facts.isVolume == false, facts.isPackage == false, facts.isAliasFile == false, facts.isSymbolicLink == false,
                  let name = facts.name, Kind(name: name, isFolder: kind == .folder) == kind,
                  FileIdentity.read(url.path) == file.identity else { throw ActionError.selection }
            return Receipt(item: file.identity, parent: FileIdentity.from(folder))
        }
    }
}
