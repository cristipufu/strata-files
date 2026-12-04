import Foundation

/// Service account credentials only. The client always authenticates at Google's own token endpoint.
package nonisolated struct GoogleStorageCredentials: Decodable, Sendable {
    package let project: String
    package let email: String
    package let privateKey: String
    package let keyID: String

    private enum CodingKeys: String, CodingKey {
        case project = "project_id", email = "client_email", privateKey = "private_key", keyID = "private_key_id", type
    }

    package static func validBucket(_ name: String) -> Bool {
        let bytes = name.utf8
        func alphanumeric(_ value: UInt8) -> Bool { (97...122).contains(value) || (48...57).contains(value) }
        guard (3...222).contains(bytes.count), let first = bytes.first, let last = bytes.last,
              alphanumeric(first), alphanumeric(last), bytes.allSatisfy({ alphanumeric($0) || [45, 46, 95].contains($0) }) else { return false }
        return name.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { (1...63).contains($0.utf8.count) }
    }

    package init(json: String) throws {
        guard json.utf8.count <= 65_536 else { throw RemoteServer.Problem.accessKey }
        do { self = try JSONDecoder().decode(Self.self, from: Data(json.utf8)) }
        catch { throw RemoteServer.Problem.accessKey }
    }

    package init(from decoder: any Decoder) throws {
        let input = try decoder.container(keyedBy: CodingKeys.self)
        guard try input.decode(String.self, forKey: .type) == "service_account" else { throw RemoteServer.Problem.accessKey }
        project = try input.decode(String.self, forKey: .project)
        email = try input.decode(String.self, forKey: .email)
        privateKey = try input.decode(String.self, forKey: .privateKey)
        keyID = try input.decode(String.self, forKey: .keyID)
        guard !project.isEmpty, project.utf8.count <= 255, email.contains("@"), email.utf8.count <= 254,
              email.utf8.allSatisfy({ (33...126).contains($0) }), !keyID.isEmpty, keyID.utf8.count <= 256,
              privateKey.hasPrefix("-----BEGIN PRIVATE KEY-----"), privateKey.contains("-----END PRIVATE KEY-----") else {
            throw RemoteServer.Problem.accessKey
        }
    }
}
