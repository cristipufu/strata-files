import Foundation

package nonisolated enum StrataLink {
    private static let scheme = "stratafiles"

    package static func accepts(_ url: URL) -> Bool {
        url.scheme?.lowercased() == scheme
    }

    /// One link keeps the selection together in a single AppKit event, even when it includes archives.
    package static func open(_ files: [URL]) -> URL? {
        guard !files.isEmpty, files.allSatisfy(\.isFileURL) else { return nil }
        return make("open", items: files.map { URLQueryItem(name: "path", value: $0.path(percentEncoded: false)) })
    }

    package static func workspace(named name: String) -> URL? {
        make("workspace", items: [URLQueryItem(name: "name", value: name)])
    }

    package static func search(_ query: String, in folder: URL?) -> URL? {
        var items = [URLQueryItem(name: "q", value: query)]
        if let folder { items.append(URLQueryItem(name: "in", value: folder.path)) }
        return make("search", items: items)
    }

    private static func make(_ action: String, items: [URLQueryItem]) -> URL? {
        var link = URLComponents()
        link.scheme = scheme
        link.host = action
        link.queryItems = items
        return link.url
    }

    package static func files(in url: URL) -> [URL] {
        guard accepts(url), url.host == "open",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return [] }
        return items.compactMap { item in
            guard item.name == "path", let path = item.value, !path.isEmpty else { return nil }
            let expanded = path.hasPrefix("~") ? (path as NSString).expandingTildeInPath : path
            return URL(filePath: expanded, directoryHint: path.hasSuffix("/") ? .isDirectory : .inferFromPath)
        }
    }
}
