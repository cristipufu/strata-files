import Foundation

/// The archive families Strata recognizes by name: the zip family, whose preview shows its size on disk and whose
/// `__MACOSX` folder Expand drops, and the formats `tar` reads.
nonisolated package enum ArchiveKind: Sendable {
    case zip
    case tar

    package init?(fileName: String) {
        let name = fileName.lowercased()
        let ext = (name as NSString).pathExtension
        if Self.zipExtensions.contains(ext) {
            self = .zip
        } else if Self.tarExtensions.contains(ext) || Self.isTarDocument(name, extension: ext) {
            self = .tar
        } else {
            return nil
        }
    }

    /// Open With and a pane's double-click leave installers, disk images and other archive-based documents alone.
    /// macOS gives a compressed TAR and a plain compressed file the same type, so check the whole name.
    package static func isArchiveDocument(_ fileName: String) -> Bool {
        let name = fileName.lowercased()
        let ext = (name as NSString).pathExtension
        return ext == "zip" || isTarDocument(name, extension: ext)
    }

    private static func isTarDocument(_ name: String, extension ext: String) -> Bool {
        tarDocumentExtensions.contains(ext) || compressedTarSuffixes.contains(where: name.hasSuffix)
    }

    private static let zipExtensions: Set<String> = ["cbz", "zip", "jar", "war", "ear", "aar", "apk", "aab", "ipa", "nupkg", "vsix", "whl", "xpi"]
    private static let tarExtensions: Set<String> = ["cbr", "cb7", "cbt", "cpio", "xar", "iso", "cab", "onepkg"]
    private static let tarDocumentExtensions: Set<String> = ["tar", "tgz", "tbz", "tbz2", "txz", "tzst", "tlz", "7z", "rar"]
    private static let compressedTarSuffixes = [".tar.gz", ".tar.bz2", ".tar.xz", ".tar.zst", ".tar.lz", ".tar.lzma", ".tar.z"]
}

