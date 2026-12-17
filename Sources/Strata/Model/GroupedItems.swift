import Foundation

/// A folder and the moves it owns. The same verified, non-overwriting moves run for creation, ⌘Z, Redo
/// and History. The directory can survive Undo when the user has since put other items in it.
nonisolated struct GroupedItems: Sendable {
    let selection: SiblingSelection
    let folder: CreatedFolders.Made

    private static var defaultName: String {
        FileOps.nameText(String(localized: "New Folder With Items", comment: "Default name when grouping selected files, as in Finder"),
                         english: "New Folder With Items")
    }

    @concurrent static func make(_ selection: SiblingSelection, copies: CopyProviders, reusing original: CreatedFolders.Made? = nil)
        async throws -> (group: Self, failure: Error?) {
        try selection.withParent { parent in
            try selection.checkItems(in: parent)
            let (folder, created) = try destination(in: parent, for: selection, original: original, copies: copies)
            do {
                return try open(folder, in: parent) { fd in
                    if !created { _ = try selection.checkDestinations(in: fd) }
                    var result = folder
                    let (moved, failure) = try selection.move(from: parent, to: fd, into: folder.url) {
                        try selection.withParent { try verify(folder, in: $0) }
                        // A member occupied the final name until it moved inside. Redo can now claim it.
                        if let original, FilePathKey(original.url) != FilePathKey(folder.url) {
                            result = try rename(folder, to: original.url, in: parent)
                        }
                    }
                    return (Self(selection: moved, folder: result), failure)
                }
            } catch {
                if created { removeIfEmpty(folder) }
                throw error
            }
        }
    }

    /// Claim a free name in one step. Redo has a fixed name and can only reuse the original directory.
    private static func destination(in parent: Int32, for selection: SiblingSelection, original: CreatedFolders.Made?,
                                    copies: CopyProviders) throws -> (CreatedFolders.Made, Bool) {
        let base = original?.url.lastPathComponent ?? defaultName
        var number = 1
        while true {
            try Task.checkCancellation()
            let name = number == 1 ? base : "\(base) \(number)"
            let url = selection.parent.appending(path: name, directoryHint: .isDirectory)
            try SiblingSelection.validate(url, copies: copies)
            if mkdirat(parent, name, 0o777) == 0 {
                let identity = try FileIdentity.read(in: parent, named: name)
                return (CreatedFolders.Made(url, identity: identity), true)
            }
            guard errno == EEXIST else { throw SiblingSelection.posixError() }
            if let original {
                let occupant = try FileIdentity.read(in: parent, named: name)
                if occupant == original.identity { return (original, false) }
                guard selection.items.contains(where: { $0.identity == occupant }) else { throw FileOps.nameTaken(name, at: url) }
                return try destination(in: parent, for: selection, original: nil, copies: copies)
            }
            number += 1
        }
    }

    private static func open<T>(_ folder: CreatedFolders.Made, in parent: Int32, _ body: (Int32) throws -> T) throws -> T {
        let fd = openat(parent, folder.url.lastPathComponent, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw SiblingSelection.posixError() }
        defer { close(fd) }
        guard try FileIdentity.read(in: fd, named: ".") == folder.identity else { throw POSIXError(.ESTALE) }
        return try body(fd)
    }

    private static func verify(_ folder: CreatedFolders.Made, in parent: Int32) throws {
        guard try FileIdentity.read(in: parent, named: folder.url.lastPathComponent) == folder.identity else {
            throw POSIXError(.ESTALE)
        }
    }

    private static func rename(_ folder: CreatedFolders.Made, to url: URL, in parent: Int32) throws -> CreatedFolders.Made {
        guard let identity = folder.identity else { throw POSIXError(.ESTALE) }
        do {
            try ExclusiveRename.move(folder.url.lastPathComponent, in: parent, to: url.lastPathComponent, in: parent, expected: identity)
        } catch POSIXError.EEXIST { throw FileOps.nameTaken(url.lastPathComponent, at: url) }
        return .init(url, identity: identity)
    }

    @concurrent func named(_ name: String, copies: CopyProviders) async throws -> Self {
        try FileOps.validateName(name)
        let url = selection.parent.appending(path: name, directoryHint: .isDirectory)
        try SiblingSelection.validate(url, copies: copies)
        return try selection.withParent { parent in
            try Task.checkCancellation()
            return Self(selection: selection, folder: try Self.rename(folder, to: url, in: parent))
        }
    }

    /// The user may have given the new folder a member's old name. Only our folder can get out of
    /// that member's way, and only when that would carry no unrelated items along with it.
    private func needsParking(in parent: Int32, contents fd: Int32) throws -> Bool {
        guard try selection.checkDestinations(in: parent, allowing: folder.identity) else { return false }
        let members = Set(selection.items.map { FilePathKey($0.name) })
        try ChosenFile.forEachName(in: fd) { name in
            guard name == ".DS_Store" || members.contains(FilePathKey(name)) else {
                throw FileOps.nameTaken(folder.url.lastPathComponent, at: folder.url)
            }
        }
        return true
    }

    struct InterruptedUndo: Sendable {
        let returned: GroupedItems
        let stillGrouped: GroupedItems
        let failure: Error
    }

    @concurrent func undo(copies: CopyProviders) async throws -> InterruptedUndo? {
        try SiblingSelection.validate(folder.url, copies: copies)
        return try selection.withParent { parent in
            try Self.open(folder, in: parent) { fd in
                try selection.checkItems(in: fd)
                for item in selection.items { try SiblingSelection.validate(item.url, copies: copies) }
                let park = try needsParking(in: parent, contents: fd)
                try Task.checkCancellation()
                let source = park
                    ? try Self.rename(folder, to: FileOps.parkingName(for: folder.url, hidden: false), in: parent)
                    : folder
                do {
                    let (returned, failure) = try selection.move(from: fd, to: parent, into: selection.parent) {
                        try selection.withParent { try Self.verify(source, in: $0) }
                    }
                    if let failure {
                        // A new occupant prevented rollback. The inverse may take only what actually returned.
                        let remaining = selection.excluding(returned)
                        return InterruptedUndo(returned: Self(selection: returned, folder: folder),
                                               stillGrouped: Self(selection: remaining, folder: source), failure: failure)
                    }
                    Self.removeIfEmpty(source)
                    return nil
                } catch {
                    if park { _ = try Self.rename(source, to: folder.url, in: parent) }
                    throw error
                }
            }
        }
    }

    private static func removeIfEmpty(_ folder: CreatedFolders.Made) {
        guard let identity = folder.identity else { return }
        FileOps.removeEmptyFolders([folder.url], identities: [folder.url.path: identity])
    }

    /// Capture the whole journal entry off the main thread. A replacement during conversion gets no ownership.
    @concurrent func historyEntry() async -> OperationLog.Entry {
        var moves: [HistoryMove] = [], identities: [String: FileIdentity] = [:]
        for item in selection.items {
            let target = folder.url.appending(path: item.name)
            moves.append(HistoryMove(from: item.url, to: target))
            identities[target.path] = item.identity
        }
        let keys = await LandedFiles.historyKeys(identities)
        var entry = OperationLog.Entry(name: SelectionFolder.actionName, kind: .group, moves: moves,
                                       containers: [folder.url.path], fileIdentities: keys)
        entry.ownership[folder.url.path] = HistoryIdentity(folder.identity?.historyKey(at: folder.url.path))
        entry.ownership[selection.parent.path] = HistoryIdentity(selection.parentIdentity.historyKey(at: selection.parent.path))
        return entry
    }

    /// Reopen a saved group only if its paths still describe this one parent, folder and set of siblings.
    static func recorded(_ entry: OperationLog.Entry) throws -> Self {
        guard entry.kind == .group, entry.containers.count == 1, let path = entry.containers.first,
              !entry.moves.isEmpty, entry.created.isEmpty, entry.replacements.isEmpty else { throw POSIXError(.EINVAL) }
        let url = URL(filePath: path, directoryHint: .isDirectory), parent = url.deletingLastPathComponent()
        func matched(_ path: String) throws -> FileIdentity {
            guard let identity = FileIdentity.read(path), let key = entry.expectation(at: path).key,
                  identity.historyKey(at: path) == key else { throw POSIXError(.ESTALE) }
            return identity
        }
        let parentIdentity = try matched(parent.path)
        let folder = CreatedFolders.Made(url, identity: try matched(path))
        var seen = Set<String>()
        let items = try entry.moves.map { move in
            try Task.checkCancellation()
            let from = URL(filePath: move.from, directoryHint: .notDirectory)
            let name = from.lastPathComponent
            guard !["", "/", ".", ".."].contains(name), !name.utf8.contains(0), seen.insert(name).inserted,
                  parent.appending(path: name).path.utf8.elementsEqual(move.from.utf8),
                  url.appending(path: name).path.utf8.elementsEqual(move.to.utf8) else { throw POSIXError(.EINVAL) }
            return SiblingSelection.Item(url: from, identity: try matched(move.to))
        }
        let selection = SiblingSelection(parent: parent, parentIdentity: parentIdentity, items: items, didMove: nil)
        let group = Self(selection: selection, folder: folder)
        try selection.withParent { parent in
            try open(folder, in: parent) { fd in
                try selection.checkItems(in: fd)
                _ = try group.needsParking(in: parent, contents: fd)
            }
        }
        return group
    }
}
