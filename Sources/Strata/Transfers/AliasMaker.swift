import Foundation

/// Finder aliases of chosen items, each under a name nothing has taken.
package nonisolated enum AliasMaker {
    package static let actionName = "Make Alias"

    package struct Made: Sendable {
        package let url: URL
        package let identity: FileIdentity?
    }

    private struct Plan {
        let bookmark: Data
        let name: String
        let keepsExtension: Bool

        init(for item: URL, in folder: URL) throws {
            bookmark = try item.bookmarkData(options: .suitableForBookmarkFile)
            let besideOriginal = RealPath.of(item.deletingLastPathComponent().path) == RealPath.of(folder.path)
            let kind = try item.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
            keepsExtension = !besideOriginal && (kind.isDirectory != true || kind.isPackage == true)
            name = besideOriginal
                ? FileOps.name(item.lastPathComponent, adding: Self.suffix, keepingExtension: false) : item.lastPathComponent
        }

        private static var suffix: String {
            FileOps.nameText(String(localized: " alias", comment: "Added to the name of an alias beside its original, like Finder: “Report.pdf alias”. Keep the leading space."),
                             english: " alias")
        }
    }

    /// Reads every item before making anything, so a missing one refuses them all. A later failure is returned with
    /// the aliases already made. macOS writes a bookmark over whatever has the name, so each is written in a new
    /// folder of its own and then claims its final name exclusively. That folder is known by its open descriptor:
    /// whatever takes its name is never written in or removed.
    @concurrent
    package static func make(of items: [URL], in folder: URL, copies: CopyProviders) async throws -> (made: [Made], failure: Error?) {
        guard !(items + [folder]).contains(where: { ReadOnlyCopies.contains($0, copies: copies) }) else { throw FileOps.insideArchiveError }
        let plans = try items.map { try Plan(for: $0, in: folder) }
        let place = RealPath.of(folder.path), name = ".strata-" + UUID().uuidString, staged = "alias"
        let parent = open(place, O_SEARCH | O_DIRECTORY | O_CLOEXEC)
        guard parent >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(parent) }
        guard mkdirat(parent, name, 0o700) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let working = URL(filePath: place, directoryHint: .isDirectory).appending(path: name, directoryHint: .isDirectory)
        let scratch = try OpenDirectory(taking: ChosenFile.openDirectory(working.path))
        let verify = { () throws in
            let current = try ChosenFile.openDirectory(working.path)
            defer { close(current) }
            try scratch.verify(reopened: current)
        }
        defer {
            scratch.withDescriptor { opened in
                unlinkat(opened, staged, 0)
                ChosenFile.removeCreatedEntry(opened, named: name, in: parent)
            }
        }
        let written = working.appending(path: staged, directoryHint: .notDirectory)
        var made: [Made] = []
        for plan in plans {
            do {
                try verify()
                try URL.writeBookmarkData(plan.bookmark, to: written)
                let identity = try scratch.withDescriptor { try FileIdentity.read(in: $0, named: staged) }
                try verify()
                let url = try Archiver.place(written, in: folder, as: plan.name, keepsExtension: plan.keepsExtension)
                made.append(Made(url: url, identity: identity))
                TransferEngine.hooks.afterLanding?(url)
            } catch {
                return (made, error)
            }
        }
        return (made, nil)
    }
}
