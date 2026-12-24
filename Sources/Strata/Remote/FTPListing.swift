import Foundation

/// RFC 3659 MLSD. Facts end at the first space. The rest of the line, including leading spaces, is the filename.
nonisolated enum FTPListing {
    private static let maximumLineBytes = 16_384

    static func entries(_ data: Data, includeUnsupported: Bool = false, stopped: () -> Bool = { Task.isCancelled }) throws -> [ListedEntry] {
        let dates = DateFormatter()
        dates.locale = Locale(identifier: "en_US_POSIX")
        dates.timeZone = TimeZone(secondsFromGMT: 0)
        dates.dateFormat = "yyyyMMddHHmmss"
        var names: Set<FilePathKey> = []
        var entries: [ListedEntry] = []
        var cursor = data.startIndex
        while cursor < data.endIndex {
            guard !stopped() else { throw CancellationError() }
            let raw = try nextLine(in: data, cursor: &cursor)
            if raw.isEmpty { continue }
            let bytes = raw.last == 13 ? raw.dropLast() : raw[...]
            guard let space = bytes.firstIndex(of: UInt8(ascii: " ")),
                  let attributes = String(bytes: bytes[..<space], encoding: .utf8),
                  let name = String(bytes: bytes[bytes.index(after: space)...], encoding: .utf8)
            else { throw CocoaError(.fileReadCorruptFile) }
            var facts: [String: String] = [:]
            for fact in attributes.split(separator: ";") {
                guard let separator = fact.firstIndex(of: "=") else { throw CocoaError(.fileReadCorruptFile) }
                let key = fact[..<separator].lowercased()
                guard facts.updateValue(String(fact[fact.index(after: separator)...]), forKey: key) == nil else { throw CocoaError(.fileReadCorruptFile) }
            }
            guard let type = facts["type"]?.lowercased() else { throw CocoaError(.fileReadCorruptFile) }
            if type == "pdir" || type == "cdir" { continue }
            guard ContainerCopies.isSafeName(name), RemoteServer.isValidPath(name), names.insert(FilePathKey(name)).inserted else { throw CocoaError(.fileReadCorruptFile) }
            let kind: ListedEntry.Kind
            let size: Int64
            switch type {
            case "dir": kind = .directory; size = 0
            case "file":
                guard let length = facts["size"].flatMap(Int64.init), length >= 0 else { throw CocoaError(.fileReadCorruptFile) }
                kind = .file; size = ListedEntry.saneSize(length)
            default:
                guard includeUnsupported else { continue }
                kind = .other; size = 0
            }
            let modified = facts["modify"].flatMap { dates.date(from: String($0.prefix(14))) }
            entries.append(ListedEntry(name: name, kind: kind, size: size, mode: kind == .directory ? 0o555 : 0o444, modified: modified, linkTarget: ""))
        }
        return entries
    }

    private static func nextLine(in data: Data, cursor: inout Data.Index) throws -> Data {
        // Include room for CR and LF after the longest line, then refuse before scanning past that bound.
        let end = data.index(cursor, offsetBy: maximumLineBytes + 2, limitedBy: data.endIndex) ?? data.endIndex
        let newline = data[cursor..<end].firstIndex(of: 10)
        let line = data[cursor..<(newline ?? end)]
        let length = line.count - (line.last == 13 ? 1 : 0)
        guard length <= maximumLineBytes else { throw CocoaError(.fileReadCorruptFile) }
        cursor = newline.map { data.index(after: $0) } ?? end
        return line
    }
}
