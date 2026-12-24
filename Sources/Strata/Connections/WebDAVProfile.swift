import Foundation

extension RemoteServer {
    /// "https://user@server:port/folder/" (https when no scheme is typed; http, dav and davs are understood too). The
    /// folder is the share's top. A user or start folder typed in its own field wins over the address's. A password
    /// belongs in the secure field, never in the address.
    package static func webdavProfile(address: String, name: String, editing: RemoteServer?,
                                      saved: [RemoteServer] = [], user: String = "",
                                      startFolder: String = "", password: String? = nil) throws -> RemoteServer {
        let typed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !typed.isEmpty else { throw Problem.host }
        let text = typed.contains("://") ? typed : "https://" + typed
        guard let url = URLComponents(string: text), let scheme = url.scheme?.lowercased(),
              let host = url.host, !host.isEmpty, url.password == nil, url.query == nil, url.fragment == nil else { throw Problem.host }
        let plain: Bool
        switch scheme {
        case "https", "davs", "webdavs": plain = false
        case "http", "dav", "webdav": plain = true
        default: throw Problem.host
        }
        guard url.rangeOfPort == nil || url.port != nil else { throw Problem.port }
        var path = try typedFolder(startFolder) ?? url.path.removingPercentEncoding ?? url.path
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        let defaultPort = plain ? 80 : 443
        var profile = RemoteServer(id: UUID().uuidString, kind: .webdav, name: host,
                                   host: host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")),
                                   user: url.user?.removingPercentEncoding.flatMap { $0.isEmpty ? nil : $0 },
                                   port: url.port == defaultPort ? nil : url.port, path: path.isEmpty || path == "/" ? nil : path)
        profile.plainHTTP = plain ? true : nil
        try profile.useTypedUser(user)
        if let problem = profile.validate() { throw problem }
        if profile.user == nil, let password, !password.isEmpty { throw Problem.passwordWithoutUser }
        return profile.namedProfile(name, editing: editing, saved: saved)
    }
}
