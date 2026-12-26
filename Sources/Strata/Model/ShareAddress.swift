import Foundation
import StrataSupport

/// The part of a NetFS address that identifies a share. A mount path is temporary. A password,
/// query or fragment belongs to the individual request and must never reach a saved connection.
package nonisolated struct ShareAddress: Codable, Equatable, Sendable {
    package struct Key: Hashable, Sendable {
        let scheme: String
        let host: String
        let port: Int?
        let user: String?
        let path: [FilePathKey]
    }

    package let url: URL
    package let key: Key
    package var string: String { url.absoluteString }

    package init?(_ source: URL) {
        guard var parts = URLComponents(url: source, resolvingAgainstBaseURL: false),
              let scheme = parts.scheme?.lowercased(), ServerConnection.schemes.contains(scheme),
              // `parts.host` leaves "%00" encoded on macOS 27.3, so the check for control characters would miss it.
              let host = parts.percentEncodedHost?.removingPercentEncoding, !host.isEmpty,
              host.rangeOfCharacter(from: .controlCharacters.union(CharacterSet(charactersIn: "/\\@?#"))) == nil,
              parts.percentEncodedUser == nil || parts.user != nil,
              parts.user?.rangeOfCharacter(from: .controlCharacters) == nil,
              let path = Self.components(of: parts.percentEncodedPath) else { return nil }
        if parts.rangeOfPort != nil {
            guard let port = parts.port, (1...65535).contains(port) else { return nil }
        }
        parts.scheme = scheme
        parts.password = nil
        parts.query = nil
        parts.fragment = nil
        guard let clean = parts.url else { return nil }
        url = clean
        key = Key(scheme: scheme == "cifs" ? "smb" : scheme, host: host.lowercased(),
                  port: parts.port, user: parts.user, path: path)
    }

    /// Split before decoding so %2F is part of the name. An export can distinguish the exact
    /// UTF-8 spelling of a name even when it looks the same. Ignore the trailing directory slash.
    private static func components(of encodedPath: String) -> [FilePathKey]? {
        var path = encodedPath[...]
        if path.first == "/" { path.removeFirst() }
        while path.last == "/" { path.removeLast() }
        guard !path.isEmpty else { return [] }
        var components: [FilePathKey] = []
        for component in path.split(separator: "/", omittingEmptySubsequences: false) {
            guard let decoded = component.removingPercentEncoding,
                  decoded.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
            components.append(FilePathKey(decoded))
        }
        return components
    }

    /// With a server name alone the user can choose the share in macOS's picker. Keep that
    /// share's path for next time, without silently changing the requested login or endpoint.
    var asksForShare: Bool { key.path.isEmpty && (key.scheme == "smb" || key.scheme == "afp") }

    package func resolvingSelection(_ selection: ShareAddress) -> ShareAddress {
        guard asksForShare, !selection.key.path.isEmpty,
              key.scheme == selection.key.scheme, key.host == selection.key.host,
              key.port == selection.key.port || selection.key.port == nil,
              key.user == nil || selection.key.user == nil || key.user == selection.key.user,
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let selected = URLComponents(url: selection.url, resolvingAgainstBaseURL: false) else { return self }
        parts.percentEncodedPath = selected.percentEncodedPath
        return parts.url.flatMap(ShareAddress.init) ?? self
    }

    package init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let text = try container.decode(String.self)
        guard let url = URL(string: text), let address = ShareAddress(url), address.string == text else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid saved share address")
        }
        self = address
    }

    package func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(string)
    }
}
