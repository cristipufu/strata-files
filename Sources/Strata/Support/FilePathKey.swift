import Foundation

/// Swift strings compare canonically equivalent spellings as equal. ExFAT and HFS+ can store both
/// spellings in one folder, so path lookups need the actual bytes.
package nonisolated struct FilePathKey: Sendable, Hashable, Comparable {
    package let spelling: String

    package init(_ spelling: String) {
        self.spelling = spelling
    }

    package init(_ url: URL) {
        self.init(PathSpelling.short(url))
    }

    package static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.spelling.utf8.elementsEqual(rhs.spelling.utf8)
    }

    package func hash(into hasher: inout Hasher) {
        var bytes = spelling
        bytes.withUTF8 { hasher.combine(bytes: UnsafeRawBufferPointer($0)) }
    }

    package static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.spelling.utf8.lexicographicallyPrecedes(rhs.spelling.utf8)
    }

    package var isRoot: Bool { spelling == "/" }

    package func contains(_ other: Self) -> Bool {
        let path = other.spelling.utf8, root = spelling.utf8
        guard path.starts(with: root) else { return false }
        return path.count == root.count || isRoot || path.dropFirst(root.count).first == UInt8(ascii: "/")
    }

    /// The part below a folder, empty for the folder itself. A leading combining mark is part of
    /// the first filename even when Swift treats it and the slash as one character.
    package func relative(to folder: Self) -> Substring? {
        guard folder.contains(self) else { return nil }
        let prefix = folder.spelling.utf8.count + (folder.isRoot ? 0 : 1)
        return Substring(spelling.utf8.dropFirst(prefix))
    }

    package func firstComponent(under folder: Self) -> String? {
        guard let path = relative(to: folder), !path.isEmpty else { return nil }
        return String(path.unicodeScalars.prefix { $0 != "/" })
    }
}
