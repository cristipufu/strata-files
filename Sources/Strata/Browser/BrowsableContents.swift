import Foundation
import StrataArchives

/// The explicit contents command for a single selection, using metadata already read for the listing.
enum BrowsableContents {
    case package(URL)
    case archive(URL)

    init?(_ selection: [FileEntry], isProviderCopy: @autoclosure () -> Bool) {
        guard selection.count == 1, let entry = selection.first else { return nil }
        if entry.isDirectory {
            guard entry.isPackage, !isProviderCopy() else { return nil }
            self = .package(entry.url)
        } else {
            guard Self.isArchive(entry) else { return nil }
            self = .archive(entry.url)
        }
    }

    static func isArchive(_ entry: FileEntry) -> Bool {
        !entry.isDirectory && !entry.isAlias && (entry.isRegular || entry.isSymlink) && ArchiveKind(fileName: entry.name) != nil
    }

    var command: StrataCommand {
        switch self {
        case .package: .showPackageContents
        case .archive: .openArchiveAsFolder
        }
    }
}
