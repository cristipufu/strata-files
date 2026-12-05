import Foundation

/// A Shared Key connection string may contain several endpoints. Only the Blob endpoint is used.
package nonisolated struct AzureBlobCredentials: Sendable {
    package let account: String
    package let endpoint: URL
    package let key: Data

    package init(connectionString: String) throws {
        guard connectionString.utf8.count <= 16_384 else { throw RemoteServer.Problem.accessKey }
        var fields: [String: String] = [:]
        for field in connectionString.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ";") {
            guard let equal = field.firstIndex(of: "=") else { throw RemoteServer.Problem.accessKey }
            let name = field[..<equal].trimmingCharacters(in: .whitespaces).lowercased()
            let value = String(field[field.index(after: equal)...]).trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, fields.updateValue(value, forKey: name) == nil else { throw RemoteServer.Problem.accessKey }
        }
        guard fields["defaultendpointsprotocol"]?.lowercased() ?? "https" == "https",
              let account = fields["accountname"], Self.validAccount(account),
              let secret = fields["accountkey"], let key = Data(base64Encoded: secret), key.count == 64 else {
            throw RemoteServer.Problem.accessKey
        }
        let suffix = fields["endpointsuffix"] ?? "core.windows.net"
        guard RemoteServer.isValidHost(suffix) else { throw RemoteServer.Problem.host }
        let address = fields["blobendpoint"] ?? "https://\(account).blob.\(suffix)"
        guard let parts = URLComponents(string: address), parts.scheme?.lowercased() == "https",
              let host = parts.host, RemoteServer.isValidHost(host), parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil, ["", "/"].contains(parts.percentEncodedPath),
              parts.port.map({ (1...65535).contains($0) }) != false, let endpoint = parts.url else { throw RemoteServer.Problem.host }
        self.account = account
        self.endpoint = endpoint
        self.key = key
    }

    package static func validContainer(_ name: String) -> Bool {
        // Storage reserves the leading dollar sign for its own containers (for example $web and $logs).
        let label = name.hasPrefix("$") ? name.dropFirst() : name[...]
        return !label.isEmpty && (3...63).contains(name.utf8.count) && label.first != "-" && name.last != "-" && !name.contains("--") &&
        label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
    }

    package static func validAccount(_ name: String) -> Bool {
        (3...24).contains(name.utf8.count) && name.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) }
    }
}
