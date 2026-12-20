import Foundation

extension RemoteServer {
    /// The chosen transport controls encryption. A pasted URL must agree with it; a password belongs in the secure field.
    package static func ftpProfile(address: String, protection: FTPProtection, name: String, start: String, user: String = "",
                                   editing: RemoteServer?, saved: [RemoteServer] = []) throws -> RemoteServer {
        let typed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let text = typed.contains("://") ? typed : protection.scheme + "://" + typed
        guard let url = URLComponents(string: text), url.scheme?.lowercased() == protection.scheme,
              let host = url.host, !host.isEmpty, url.password == nil, url.query == nil, url.fragment == nil else { throw Problem.host }
        guard url.rangeOfPort == nil || url.port != nil else { throw Problem.port }
        let folder = start.trimmingCharacters(in: .whitespacesAndNewlines)
        let path = folder.isEmpty ? url.path : folder
        var profile = RemoteServer(id: UUID().uuidString, kind: .ftp, name: host,
                                   host: host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")), user: url.user,
                                   port: url.port, path: path.isEmpty ? nil : path, ftpProtection: protection)
        try profile.useTypedUser(user)
        if let problem = profile.validate() { throw problem }
        return profile.namedProfile(name, editing: editing, saved: saved)
    }
}
