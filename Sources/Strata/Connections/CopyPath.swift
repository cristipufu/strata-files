import Foundation
import StrataSupport

/// A provider's absolute path and its local file URL meet at the copy's root. Only a file URL
/// can belong to that root. The provider owns any further mapping to the name it listed.
package nonisolated enum CopyPath {
    package static func path(of url: URL, top: URL) -> String? {
        guard url.isFileURL, top.isFileURL else { return nil }
        return FilePathKey(url).relative(to: FilePathKey(top)).map { "/" + $0 }
    }

    package static func url(for path: String, top: URL) -> URL {
        PathSpelling.normalizedComponents(path).reduce(top) { $0.appending(path: $1) }
    }
}
