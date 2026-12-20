import Foundation
import StrataSupport

nonisolated enum FileRemoval {
    typealias Entry = (name: String, identity: FileIdentity)
    typealias Listing = (Int32) throws -> [Entry]
    private static let maximumDepth = 512

    /// Keep one open directory per level without retaining listing streams or growing the call stack.
    private struct Folder {
        let name: String
        let directory: OpenDirectory
        var children: ArraySlice<Entry>

        func verify(in parent: OpenDirectory) throws {
            try parent.withDescriptor { try directory.verify(in: $0, named: name) }
        }

        mutating func removeFilesUntilNextFolder(depth: Int, listing: Listing) throws -> Folder? {
            while let child = children.popFirst() {
                if let folder = try removeOrOpen(child, in: directory, depth: depth, listing: listing) {
                    return folder
                }
            }
            return nil
        }
    }

    static func remove(_ entry: Entry, verifiedParent: () throws -> OpenDirectory, listing: Listing) throws {
        guard DirectoryEntryName.isChild(entry.name) else { throw POSIXError(.EINVAL) }
        guard let root = try removeOrOpen(entry, in: verifiedParent(), depth: 0, listing: listing) else { return }
        var folders = [root]
        while var folder = folders.popLast() {
            // A moved tree still looks intact from inside. Recheck the whole path after each
            // listing and when resuming a parent, including before removing an empty folder.
            var parent = try verifiedParent()
            for ancestor in folders {
                try ancestor.verify(in: parent)
                parent = ancestor.directory
            }
            if folder.children.isEmpty {
                try finish(folder, in: parent)
                continue
            }
            try folder.verify(in: parent)
            let next = try folder.removeFilesUntilNextFolder(depth: folders.count + 1, listing: listing)
            folders.append(folder)
            if let next { folders.append(next) }
        }
    }

    private static func removeOrOpen(_ entry: Entry, in parent: OpenDirectory, depth: Int, listing: Listing) throws -> Folder? {
        try parent.withDescriptor { fd in
            let info = try FileIdentity.status(in: fd, named: entry.name)
            guard FileIdentity.from(info) == entry.identity else { throw FileIdentity.Mismatch() }
            guard info.st_mode & S_IFMT == S_IFDIR else {
                guard unlinkat(fd, entry.name, 0) == 0 else { throw posixError() }
                return nil
            }
            guard depth < maximumDepth else { throw POSIXError(.ELOOP) }
            let directory = try OpenDirectory(in: fd, named: entry.name, matching: entry.identity)
            let children = try directory.withDescriptor(listing)
            guard children.allSatisfy({ DirectoryEntryName.isChild($0.name) }) else { throw POSIXError(.EINVAL) }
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
