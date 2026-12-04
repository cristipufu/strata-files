import CryptoKit
import Foundation

nonisolated struct AzureBlobSigning: Sendable {
    let credentials: AzureBlobCredentials
    static let version = "2023-11-03"

    private func signature(_ fields: [String]) -> String {
        let message = Data(fields.joined(separator: "\n").utf8)
        return Data(HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: credentials.key))).base64EncodedString()
    }

    private static func stamp(_ date: Date, http: Bool) -> String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(secondsFromGMT: 0)
        format.dateFormat = http ? "EEE, dd MMM yyyy HH:mm:ss 'GMT'" : "yyyy-MM-dd'T'HH:mm:ss'Z'"
        return format.string(from: date)
    }

    func sign(_ request: inout URLRequest, date: Date = Date()) throws {
        guard let url = request.url, let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { throw S3Error.badResponse }
        request.setValue(Self.version, forHTTPHeaderField: "x-ms-version")
        request.setValue(Self.stamp(date, http: true), forHTTPHeaderField: "x-ms-date")
        let standard = ["Content-Encoding", "Content-Language", "Content-Length", "Content-MD5", "Content-Type", "Date",
                        "If-Modified-Since", "If-Match", "If-None-Match", "If-Unmodified-Since", "Range"]
        var fields = [request.httpMethod ?? "GET"]
        for name in standard {
            let value = request.value(forHTTPHeaderField: name) ?? ""
            fields.append(name == "Content-Length" && value == "0" ? "" : value)
        }
        let headers = (request.allHTTPHeaderFields ?? [:]).map { ($0.key.lowercased(), $0.value) }.filter { $0.0.hasPrefix("x-ms-") }
        fields += headers.sorted { $0.0 < $1.0 }.map { $0.0 + ":" + $0.1.trimmingCharacters(in: .whitespaces) }
        fields.append("/" + credentials.account + components.percentEncodedPath)
        let query = Dictionary(grouping: components.queryItems ?? [], by: { $0.name.lowercased() })
        fields += query.keys.sorted().map { key in key + ":" + (query[key] ?? []).map { $0.value ?? "" }.sorted().joined(separator: ",") }
        request.setValue("SharedKey " + credentials.account + ":" + signature(fields), forHTTPHeaderField: "Authorization")
    }

    /// The SAS grants read access only to one blob and requires HTTPS.
    func downloadQuery(container: String, key: String, expires: Int, date: Date, versionID: String? = nil) throws -> [(String, String)] {
        guard (1...604_800).contains(expires), !container.isEmpty, !key.isEmpty else { throw S3Error.badResponse }
        let expiry = Self.stamp(date.addingTimeInterval(Double(expires)), http: false)
        let resource = "/blob/" + credentials.account + "/" + container + "/" + key
        let type = versionID == nil ? "b" : "bv"
        let fields = ["r", "", expiry, resource, "", "", "https", Self.version, type, versionID ?? "", "", "", "", "", "", ""]
        var query = [("sv", Self.version), ("spr", "https"), ("se", expiry), ("sr", type), ("sp", "r"), ("sig", signature(fields))]
        if let versionID { query.append(("versionid", versionID)) }
        return query
    }
}
