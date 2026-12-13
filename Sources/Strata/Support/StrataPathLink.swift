import Foundation

/// A terminal command selects files, including archives. One link keeps all its paths in the same AppKit event.
package nonisolated enum StrataPathLink {
    package static func make(_ files: [URL]) -> URL? {
        guard !files.isEmpty, files.allSatisfy(\.isFileURL) else { return nil }
        var link = URLComponents()
        link.scheme = "strata"
        link.host = "open"
        link.queryItems = files.map { URLQueryItem(name: "path", value: $0.path(percentEncoded: false)) }
        return link.url
    }

    package static func files(in url: URL) -> [URL] {
        guard url.scheme == "strata", url.host == "open",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return [] }
        return items.compactMap { item in
            guard item.name == "path", let path = item.value, !path.isEmpty else { return nil }
            let expanded = path.hasPrefix("~") ? (path as NSString).expandingTildeInPath : path
            return URL(filePath: expanded, directoryHint: path.hasSuffix("/") ? .isDirectory : .inferFromPath)
        }
    }
}
