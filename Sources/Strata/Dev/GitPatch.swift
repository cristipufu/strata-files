import Foundation

/// A unified diff keeps Git's hunk boundaries and both source coordinates, including blank lines.
package nonisolated struct GitPatch: Sendable {
    package enum Kind: Sendable { case context, added, removed, hunk, note }
    package struct Line: Sendable {
        package let kind: Kind
        package let old: Int?
        package let new: Int?
        package let text: String
        package let displayText: String
    }
    package enum Result: Sendable { case patch(GitPatch), empty, emptyFile, binary, tooLarge, unavailable, conflict, directory }
    package static let byteLimit = 1024 * 1024
    private static let rowLimit = 10_000
    private static let lineLimit = 4096
    package private(set) var lines: [Line] = []
    package private(set) var additions = 0
    package private(set) var deletions = 0
    package private(set) var longestLine = 0

    private mutating func append(_ kind: Kind, _ text: String, old: Int? = nil, new: Int? = nil) {
        let display = GitDiffText.visible(text, tab: "    ")
        lines.append(Line(kind: kind, old: old, new: new, text: text, displayText: display))
        let columns = display.utf8.count
        longestLine = max(longestLine, columns)
        if kind == .added { additions += 1 }
        if kind == .removed { deletions += 1 }
    }

    package static func addedFile(_ data: Data) -> Result {
        guard data.count <= byteLimit else { return .tooLarge }
        guard !data.isEmpty else { return .emptyFile }
        guard !data.contains(0), String(data: data, encoding: .utf8) != nil else { return .binary }
        let rows = data.split(separator: 10, maxSplits: rowLimit, omittingEmptySubsequences: false)
        let count = rows.count - (data.last == 10 ? 1 : 0)
        let metadataRows = data.last == 10 ? 1 : 2
        guard count + metadataRows <= rowLimit, rows.last?.contains(10) != true else { return .tooLarge }
        var patch = Self()
        patch.append(.hunk, "@@ -0,0 +1,\(count) @@")
        for (index, bytes) in rows.prefix(count).enumerated() {
            guard !Task.isCancelled else { return .unavailable }
            guard bytes.count <= lineLimit else { return .tooLarge }
            patch.append(.added, lineText(bytes), new: index + 1)
        }
        if data.last != 10 { patch.append(.note, #"\ No newline at end of file"#) }
        return .patch(patch)
    }

    private static func lineText(_ bytes: Data.SubSequence) -> String {
        String(decoding: bytes.last == 13 ? bytes.dropLast() : bytes[...], as: UTF8.self)
    }

    private static func start(_ range: Substring, sign: Character) -> Int? {
        guard range.first == sign, let n = Int(range.dropFirst().prefix(while: { $0 != "," })),
              n >= 0, n <= Int.max - rowLimit - 1 else { return nil }
        return n
    }

    package static func parse(_ data: Data, allowsRenamePair: Bool = false) -> Result {
        guard data.count <= byteLimit else { return .tooLarge }
        var patch = Self()
        var coordinates: (old: Int, new: Int)?
        var headers = 0
        for bytes in data.split(separator: 10, maxSplits: rowLimit + 32) {
            guard !Task.isCancelled else { return .unavailable }
            guard bytes.count <= lineLimit, !bytes.contains(10), patch.lines.count < rowLimit else { return .tooLarge }
            let line = lineText(bytes)
            if line.hasPrefix("diff --git ") {
                // A stale selection must never silently show a whole directory.
                headers += 1
                guard headers == 1 || (headers == 2 && allowsRenamePair) else { return .unavailable }
                coordinates = nil
                if headers == 2 { patch.append(.note, line) }
                continue
            }
            if line.hasPrefix("@@ ") {
                let fields = line.split(separator: " ", maxSplits: 3)
                guard fields.count == 4, let old = start(fields[1], sign: "-"), let new = start(fields[2], sign: "+"),
                      fields[3].hasPrefix("@@") else { return .unavailable }
                coordinates = (old, new)
                patch.append(.hunk, line)
            } else if var at = coordinates {
                let content = String(line.dropFirst())
                switch line.first {
                case "+": patch.append(.added, content, new: at.new); at.new += 1
                case "-": patch.append(.removed, content, old: at.old); at.old += 1
                case " ": patch.append(.context, content, old: at.old, new: at.new); at.old += 1; at.new += 1
                case "\\": patch.append(.note, line)
                default: return .unavailable
                }
                coordinates = at
            } else if line.hasPrefix("Binary files ") || line == "GIT binary patch" {
                return .binary
            } else if ["old mode ", "new mode ", "new file mode ", "deleted file mode ", "rename from ", "rename to ",
                       "copy from ", "copy to "].contains(where: line.hasPrefix) {
                patch.append(.note, line)
            }
        }
        return patch.lines.isEmpty ? .empty : .patch(patch)
    }
}

/// Keep invisible direction overrides and control characters visible during code review. Git arguments and Copy use the originals.
package nonisolated enum GitDiffText {
    package static func visible(_ text: String, tab: String = #"\t"#) -> String {
        if text.utf8.allSatisfy({ (32...126).contains($0) }) { return text }
        var shown = ""
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 9: shown += tab
            case 0...31, 127...159, 0x061C, 0x200E...0x200F, 0x2028...0x202E, 0x2066...0x2069:
                shown += "\\u{" + String(scalar.value, radix: 16, uppercase: true) + "}"
            default: shown.unicodeScalars.append(scalar)
            }
        }
        return shown
    }
}
