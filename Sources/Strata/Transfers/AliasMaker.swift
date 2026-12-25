import Foundation
import StrataModel
import StrataSupport

/// Finder aliases of chosen items, each under a name nothing has taken.
package nonisolated enum AliasMaker {
    package static let actionName = "Make Alias"

    package struct Made: Sendable {
        package let url: URL
        package let identity: FileIdentity
    }

    private struct Plan {
        let source: ChosenFile.Snapshot
        let bookmark: Data
        let name: String
        let keepsExtension: Bool

        init(for item: URL, in destination: String, copies: CopyProviders, expected: TransferSelection?) throws {
            try Task.checkCancellation()
            guard item.isFileURL, DirectoryEntryName.isChild(item.lastPathComponent),
                  !item.path.utf8.contains(0) else { throw CocoaError(.fileReadInvalidFileName) }
            let parent = RealPath.of(item.deletingLastPathComponent().path)
            let resolved = URL(filePath: parent, directoryHint: .isDirectory).appending(path: item.lastPathComponent)
            guard !ReadOnlyCopies.contains(item, copies: copies), !ReadOnlyCopies.contains(resolved, copies: copies) else {
                throw FileOps.insideArchiveError
            }
            guard let source = ChosenFile.Snapshot.capture(item) else { throw FileIdentity.Mismatch() }
            if let expected, expected.sources[item.lexicallyStandardized.path] != source.identity { throw FileIdentity.Mismatch() }
            self.source = source
            bookmark = try item.bookmarkData(options: .suitableForBookmarkFile)
            let kind = try item.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
            guard source.isCurrent else { throw FileIdentity.Mismatch() }
            let besideOriginal = parent == destination
            keepsExtension = !besideOriginal && (kind.isDirectory != true || kind.isPackage == true)
            name = besideOriginal
                ? FileOps.name(item.lastPathComponent, adding: Self.suffix, keepingExtension: false) : item.lastPathComponent
        }

        private static var suffix: String {
            FileOps.nameText(String(localized: " alias", comment: "Added to the name of an alias beside its original, like Finder: “Report.pdf alias”. Keep the leading space."),
                             english: " alias")
        }
    }

    /// Check every original before making anything. On a later failure the caller still owns the
    /// aliases already installed, including the responsibility to register their Undo.
    @concurrent
    package static func make(of items: [URL], in folder: URL, copies: CopyProviders,
                             expected: TransferSelection?) async throws -> (made: [Made], failure: Error?) {
        guard !items.isEmpty else { return ([], nil) }
        try Task.checkCancellation()
        let destination = try AliasDestination(folder, copies: copies, expected: expected?.folder)
        let plans = try items.map { try Plan(for: $0, in: destination.resolved.path, copies: copies, expected: expected) }
        return try destination.withStagingFolder { staging in
            var made: [Made] = []
            for plan in plans {
                do {
                    try Task.checkCancellation()
                    guard plan.source.isCurrent else { throw FileIdentity.Mismatch() }
                    let alias = try staging.place(plan.bookmark, as: plan.name, keepingExtension: plan.keepsExtension)
                    made.append(alias)
                    TransferEngine.hooks.afterLanding?(alias.url)
                } catch {
                    return (made, error)
                }
            }
            return (made, nil)
        }
    }
}
