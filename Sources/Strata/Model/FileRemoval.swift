import Foundation

nonisolated enum FileRemoval {
    typealias Entry = (name: String, identity: FileIdentity)
    typealias Listing = (Int32) throws -> [Entry]
    private static let maximumDepth = 512

    /// Keep one open directory per level without retaining listing streams or growing the call stack.
    private struct Folder {
        let name: String
        let directory: OpenDirectory
        var children: ArraySlice<Entry>
    }

    static func remove(_ entry: Entry, in parent: OpenDirectory, listing: Listing) throws {
        guard let root = try removeOrOpen(entry, in: parent, depth: 0, listing: listing) else { return }
        var folders = [root]
        while let last = folders.indices.last {
            if let child = folders[last].children.popFirst() {
                if let folder = try removeOrOpen(child, in: folders[last].directory, depth: folders.count, listing: listing) {
                    folders.append(folder)
                }
            } else {
                let empty = folders.removeLast()
                try finish(empty, in: folders.last?.directory ?? parent)
            }
        }
    }

    private static func removeOrOpen(_ entry: Entry, in parent: OpenDirectory, depth: Int, listing: Listing) throws -> Folder? {
        try parent.withDescriptor { fd in
            var info = stat()
            guard fstatat(fd, entry.name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw posixError() }
            guard FileIdentity.from(info) == entry.identity else { throw FileIdentity.Mismatch() }
            guard info.st_mode & S_IFMT == S_IFDIR else {
                guard unlinkat(fd, entry.name, 0) == 0 else { throw posixError() }
                return nil
            }
            guard depth < maximumDepth else { throw POSIXError(.ELOOP) }
            let directory = try OpenDirectory(in: fd, named: entry.name, matching: entry.identity)
            let children = try directory.withDescriptor(listing)
            // A folder can move while a slow listing is in progress.
            if !children.isEmpty { try directory.verify(in: fd, named: entry.name) }
            return Folder(name: entry.name, directory: directory, children: children[...])
        }
    }

    private static func finish(_ folder: Folder, in parent: OpenDirectory) throws {
        try parent.withDescriptor { fd in
            defer { withExtendedLifetime(folder.directory) {} }
            try folder.directory.verify(in: fd, named: folder.name)
            guard unlinkat(fd, folder.name, AT_REMOVEDIR) == 0 else { throw posixError() }
        }
    }

    private static func posixError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}
