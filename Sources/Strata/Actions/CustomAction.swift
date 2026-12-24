import Foundation

package nonisolated struct CustomAction: Codable, Identifiable, Equatable, Sendable {
    package enum Scope: String, Codable, Sendable, CaseIterable {
        case files, folders, both
    }

    package struct Tool: Codable, Equatable, Sendable {
        package let path: String
        package let resolvedPath: String
        package let digest: Data

        package init(path: String, resolvedPath: String, digest: Data) {
            self.path = path
            self.resolvedPath = resolvedPath
            self.digest = digest
        }

        package func matches(_ other: Tool) -> Bool {
            path.utf8.elementsEqual(other.path.utf8) && resolvedPath.utf8.elementsEqual(other.resolvedPath.utf8) && digest == other.digest
        }
    }

    package struct Shortcut: Codable, Identifiable, Equatable, Sendable {
        package let id: UUID
        package let name: String

        package init(id: UUID, name: String) {
            self.id = id
            self.name = name
        }

        package init(from decoder: any Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            id = try fields.actionIdentifier(forKey: .id)
            name = try fields.decode(String.self, forKey: .name)
        }
    }

    package enum Target: Codable, Equatable, Sendable {
        case tool(Tool)
        case shortcut(Shortcut)
    }

    package static let maximumActions = 64
    package static let maximumItems = 256
    private static let maximumExtensionBytes = 1024

    package let id: UUID
    package let name: String
    package let symbol: String
    package var enabled: Bool
    package let scope: Scope
    package let extensions: Set<String>
    package let onBackground: Bool
    package let target: Target

    package init(id: UUID, name: String, symbol: String, enabled: Bool, scope: Scope,
                 extensions: Set<String>, onBackground: Bool, target: Target) {
        self.id = id
        self.name = name
        self.symbol = symbol
        self.enabled = enabled
        self.scope = scope
        self.extensions = extensions
        self.onBackground = onBackground
        self.target = target
    }

    package init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.actionIdentifier(forKey: .id)
        name = try fields.decode(String.self, forKey: .name)
        symbol = try fields.decodeIfPresent(String.self, forKey: .symbol) ?? ""
        enabled = try fields.decode(Bool.self, forKey: .enabled)
        scope = try fields.decode(Scope.self, forKey: .scope)
        extensions = try fields.decode(Set<String>.self, forKey: .extensions)
        onBackground = try fields.decode(Bool.self, forKey: .onBackground)
        target = try fields.decode(Target.self, forKey: .target)
    }

    package var extensionList: String {
        let fields = extensions.sorted()
        let spaced = fields.joined(separator: ", ")
        return spaced.utf8.count <= Self.maximumExtensionBytes ? spaced : fields.joined(separator: ",")
    }

    /// Converting a URL to an argument must not discard a host or reinterpret an escaped slash or null byte.
    static func validLocalURL(_ url: URL) -> Bool {
        guard url.isFileURL, url.user == nil, url.password == nil, url.port == nil,
              url.query == nil, url.fragment == nil else { return false }
        if let host = url.host, !host.isEmpty, host.lowercased() != "localhost" { return false }
        let path = url.path
        guard validPath(path) else { return false }
        let expected = url.hasDirectoryPath ? path + "/" : path
        return url.path(percentEncoded: false).utf8.elementsEqual(expected.utf8)
    }

    static func validPath(_ path: String) -> Bool {
        let bytes = path.utf8, slash = UInt8(ascii: "/")
        guard bytes.first == slash, bytes.count < Int(PATH_MAX), !bytes.contains(0) else { return false }
        return bytes.dropFirst().split(separator: slash, omittingEmptySubsequences: false).allSatisfy {
            !$0.isEmpty && !$0.elementsEqual(".".utf8) && !$0.elementsEqual("..".utf8)
        }
    }

    // Keep joiners used in ordinary words and emoji. Line breaks and direction overrides can disguise the next path.
    private static let hiddenControls = CharacterSet.controlCharacters.union(.newlines)
        .subtracting(CharacterSet(charactersIn: "\u{200c}\u{200d}"))

    /// Escape only for display. A filename can contain a line break, a quote and even a literal backslash-n.
    package static func displayPath(_ path: String) -> String {
        guard path.rangeOfCharacter(from: hiddenControls) != nil else { return path }
        var result = ""
        for scalar in String(reflecting: path).unicodeScalars {
            if hiddenControls.contains(scalar) { result += "\\u{\(String(scalar.value, radix: 16))}" }
            else { result.unicodeScalars.append(scalar) }
        }
        return result
    }

    static func validShortcutName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 1024 && name.rangeOfCharacter(from: hiddenControls) == nil
    }

    package static func validName(_ name: String, excluding id: UUID, among actions: [CustomAction]) -> Bool {
        validName(name) && !actions.contains {
            $0.id != id && $0.name.caseInsensitiveCompare(name) == .orderedSame
        }
    }

    static func validName(_ name: String) -> Bool {
        name.utf8.count <= 512 && (1...64).contains(name.count) && name == name.trimmingCharacters(in: .whitespacesAndNewlines)
            && name.rangeOfCharacter(from: hiddenControls) == nil
    }

    package static func extensions(from text: String) throws -> Set<String> {
        guard text.utf8.count <= maximumExtensionBytes else { throw ActionError.extensions }
        var result: Set<String> = []
        for field in text.split(separator: ",", omittingEmptySubsequences: false) {
            var value = field.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if value.hasPrefix(".") { value.removeFirst() }
            guard (1...32).contains(value.count),
                  value.allSatisfy({ $0.isLetter || $0.isNumber || "+_-".contains($0) }) else { throw ActionError.extensions }
            result.insert(value)
        }
        // Case conversion can expand the stored spelling. It must still be a valid editor input.
        guard !result.isEmpty, result.joined(separator: ",").utf8.count <= maximumExtensionBytes else { throw ActionError.extensions }
        return result
    }
}
