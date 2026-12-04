import CryptoKit
import Foundation
import Security

/// Signs locally with a service account's RSA key. JSON-supplied token endpoints are never contacted.
nonisolated final class GoogleStorageAuth: @unchecked Sendable {
    let identity: GoogleStorageCredentials
    private let signingKey: SecKey
    static let tokenEndpoint = URL(string: "https://oauth2.googleapis.com/token")!

    init(_ credentials: GoogleStorageCredentials) throws {
        identity = credentials
        let lines = credentials.privateKey.split(whereSeparator: \.isNewline)
        guard lines.first == "-----BEGIN PRIVATE KEY-----", lines.last == "-----END PRIVATE KEY-----",
              let der = Data(base64Encoded: lines.dropFirst().dropLast().joined()) else { throw RemoteServer.Problem.accessKey }
        var packet = DER(der)
        var sequence = try DER(packet.read(0x30))
        guard packet.isEmpty, try sequence.read(0x02) == Data([0]) else { throw RemoteServer.Problem.accessKey }
        let algorithm = try sequence.read(0x30)
        let rsaOID = Data([0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01])
        guard algorithm == rsaOID || algorithm == rsaOID + Data([5, 0]) else { throw RemoteServer.Problem.accessKey }
        let rsa = try sequence.read(0x04)
        let options: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPrivate]
        guard sequence.isEmpty, let key = SecKeyCreateWithData(rsa as CFData, options as CFDictionary, nil),
              SecKeyIsAlgorithmSupported(key, .sign, .rsaSignatureMessagePKCS1v15SHA256) else { throw RemoteServer.Problem.accessKey }
        signingKey = key
    }

    private struct DER {
        private var bytes: Data.SubSequence
        init(_ data: Data) { bytes = data[...] }
        var isEmpty: Bool { bytes.isEmpty }
        mutating func read(_ tag: UInt8) throws -> Data {
            guard bytes.popFirst() == tag, let lengthByte = bytes.popFirst() else { throw RemoteServer.Problem.accessKey }
            var count = Int(lengthByte)
            if count >= 128 {
                let digits = count - 128
                guard (1...3).contains(digits), bytes.count >= digits else { throw RemoteServer.Problem.accessKey }
                count = bytes.prefix(digits).reduce(0) { $0 * 256 + Int($1) }
                bytes = bytes.dropFirst(digits)
            }
            guard bytes.count >= count else { throw RemoteServer.Problem.accessKey }
            let value = Data(bytes.prefix(count))
            bytes = bytes.dropFirst(count)
            return value
        }
    }

    private func signature(_ text: String) throws -> Data {
        guard let data = SecKeyCreateSignature(signingKey, .rsaSignatureMessagePKCS1v15SHA256, Data(text.utf8) as CFData, nil) else {
            throw RemoteServer.Problem.accessKey
        }
        return data as Data
    }

    private func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    func assertion(at date: Date) throws -> String {
        let issued = Int(date.timeIntervalSince1970)
        let header = ["alg": "RS256", "typ": "JWT", "kid": identity.keyID]
        let claims: [String: Any] = ["iss": identity.email, "aud": Self.tokenEndpoint.absoluteString,
                                     "scope": "https://www.googleapis.com/auth/devstorage.read_write", "iat": issued, "exp": issued + 3600]
        let claim = try base64URL(JSONSerialization.data(withJSONObject: header)) + "." + base64URL(JSONSerialization.data(withJSONObject: claims))
        return try claim + "." + base64URL(signature(claim))
    }

    func downloadLink(bucket: String, key: String, expires: Int, date: Date) throws -> URL {
        guard !key.isEmpty, (1...604_800).contains(expires) else { throw S3Error.badResponse }
        let clock = DateFormatter()
        clock.locale = Locale(identifier: "en_US_POSIX")
        clock.timeZone = TimeZone(secondsFromGMT: 0)
        clock.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        let timestamp = clock.string(from: date)
        let scope = "\(timestamp.prefix(8))/auto/storage/goog4_request"
        let query = S3Signer.canonicalQuery([("X-Goog-Algorithm", "GOOG4-RSA-SHA256"), ("X-Goog-Credential", identity.email + "/" + scope),
                                            ("X-Goog-Date",timestamp), ("X-Goog-Expires",String(expires)), ("X-Goog-SignedHeaders","host")])
        let path = "/" + bucket + "/" + S3Signer.encode(key, keepSlash: true)
        let canonical = ["GET",path,query,"host:storage.googleapis.com\n","host","UNSIGNED-PAYLOAD"].joined(separator: "\n")
        let signed = ["GOOG4-RSA-SHA256",timestamp,scope,S3Signer.hex(SHA256.hash(data: Data(canonical.utf8)))].joined(separator: "\n")
        let result = try signature(signed).map { String(format: "%02x", $0) }.joined()
        guard let url = URL(string: "https://storage.googleapis.com" + path + "?" + query + "&X-Goog-Signature=" + result) else { throw S3Error.badResponse }
        return url
    }
}

actor GoogleStorageToken {
    private struct Token: Decodable { let access_token: String; let expires_in: Int }
    private var cached: (value: String, until: Date)?
    let auth: GoogleStorageAuth
    let http: ObjectHTTP

    init(auth: GoogleStorageAuth, http: ObjectHTTP) {
        self.auth = auth
        self.http = http
    }

    func get() async throws -> String {
        if let cached, cached.until > Date() { return cached.value }
        let start = Date()
        let assertion = try auth.assertion(at: start)
        var request = URLRequest(url: GoogleStorageAuth.tokenEndpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let data = Data(("grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Ajwt-bearer&assertion=" + assertion).utf8)
        let (body, response) = try await http.response(request, uploading: data, maximum: 64 << 10)
        guard (200..<300).contains(response.statusCode) else { throw S3Error.service(status: response.statusCode, code: "Google OAuth", message: "") }
        let token = try JSONDecoder().decode(Token.self, from: body)
        guard !token.access_token.isEmpty, token.access_token.utf8.allSatisfy({ (33...126).contains($0) }),
              (1...86_400).contains(token.expires_in) else { throw S3Error.badResponse }
        cached = (token.access_token, start.addingTimeInterval(Double(token.expires_in - 60)))
        return token.access_token
    }
}
