import Foundation

extension RemoteServer {
    /// The chosen transport controls encryption. A pasted URL must agree with it; a password belongs in the secure field.
    package static func ftpProfile(address: String, protection: FTPProtection, name: String, start: String,
                                   editing: RemoteServer?) throws -> RemoteServer {
        let typed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = typed.contains("://") ? typed : protection.scheme + "://" + typed
        guard let url = URLComponents(string: text), url.scheme?.lowercased() == protection.scheme,
              let host = url.host, !host.isEmpty, url.password == nil, url.query == nil, url.fragment == nil else { throw Problem.host }
        guard url.rangeOfPort == nil || url.port != nil else { throw Problem.port }
        let folder = start.trimmingCharacters(in: .whitespacesAndNewlines)
        let path = folder.isEmpty ? url.path : folder
        let label = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let profile = RemoteServer(id: editing?.id ?? UUID().uuidString, kind: .ftp, name: label.isEmpty ? host : label,
                                   host: host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")), user: url.user,
                                   port: url.port, path: path.isEmpty ? nil : path, ftpProtection: protection)
        if let problem = profile.validate() { throw problem }
        return profile
    }
}
