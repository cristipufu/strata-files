import Darwin
import Foundation

/// Guards background text reads and content indexing against materializing dataless cloud placeholders (`SF_DATALESS`).
nonisolated package enum DatalessFile {
    package static func isDataless(_ status: stat) -> Bool {
        status.st_flags & UInt32(SF_DATALESS) != 0
    }

    package static func isDataless(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && isDataless(info)
    }

    package static func containsDataless(_ url: URL, isDataless: (URL) -> Bool = { isDataless($0.path) }) -> Bool {
        if isDataless(url) { return true }
        let members = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? []
        return members.contains(where: isDataless)
    }

    /// Whether this thread reads without fetching: inside `withoutMaterializing`, or on a thread kept that way.
    package static var materializesNothing: Bool {
        getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD) == IOPOL_MATERIALIZE_DATALESS_FILES_OFF
    }

    /// Runs `body` with thread-scoped VFS materialization disabled so opening or reading a dataless file fails
    /// immediately (`EDEADLK`) instead of blocking on a cloud download.
    package static func withoutMaterializing<T>(_ body: () throws -> T) rethrows -> T {
        let previous = getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
        if previous >= 0, previous != IOPOL_MATERIALIZE_DATALESS_FILES_OFF {
            _ = setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD,
                               IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
        }
        defer {
            if previous >= 0, previous != IOPOL_MATERIALIZE_DATALESS_FILES_OFF {
                _ = setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, previous)
            }
        }
        return try body()
    }
}

/// The start of a text file, decoded, with line endings normalized to `\n`.
nonisolated package struct TextFile: Sendable {
    package static let limit = 512 * 1024

    package let text: String
    /// True when the file is longer than what was read.
    package let isTruncated: Bool

    package init(text: String, isTruncated: Bool) {
        self.text = text
        self.isTruncated = isTruncated
    }

    /// Not a regular file of text: binary data, a device, a pipe (a preview leaves it to Quick Look).
    package struct NotText: Error {
        package init() {}
    }

    /// Reads at most `limit` bytes of `url`, cut at a line boundary. Throws `NotText` for binary data.
    package static func read(_ url: URL, limit: Int = TextFile.limit) throws -> TextFile {
        let plainTXT = url.pathExtension.lowercased() == "txt"
        let (data, truncated, hint) = try readPrefix(url, limit: limit, followingSymlinks: true, readEncoding: plainTXT)
        var bytes = data
        if truncated, let lastNewline = bytes.lastIndex(of: 0x0A) { bytes = bytes[..<lastNewline] }
        let txt = plainTXT ? TXTEncoding(hint: hint, partial: truncated && bytes.count == data.count) : nil
        guard let text = decode(bytes, txt: txt) else { throw NotText() }
        return TextFile(text: normalizeNewlines(text), isTruncated: truncated)
    }

    /// Up to `limit` bytes from the start of `url`, and whether there was more.
    package static func readPrefix(_ url: URL, limit: Int, followingSymlinks: Bool = true) throws -> (Data, Bool) {
        let (data, truncated, _) = try readPrefix(url, limit: limit, followingSymlinks: followingSymlinks, readEncoding: false)
        return (data, truncated)
    }

    private static func readPrefix(_ url: URL, limit: Int, followingSymlinks: Bool,
                                   readEncoding: Bool) throws -> (Data, Bool, String.Encoding?) {
        guard limit >= 0, limit < Int.max, !DatalessFile.isDataless(url.path) else { throw NotText() }
        return try DatalessFile.withoutMaterializing {
            // A name ending in .txt can still be a FIFO or a device. Open without waiting for a writer and
            // inspect that descriptor, so a path replacement cannot bypass the regular-file check.
            let path = followingSymlinks ? url.path : PathSpelling.system(url.path)
            let descriptor = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | (followingSymlinks ? 0 : O_NOFOLLOW_ANY))
            guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            defer { try? handle.close() }
            var status = stat()
            guard fstat(descriptor, &status) == 0, status.st_mode & S_IFMT == S_IFREG,
                  !DatalessFile.isDataless(status) else { throw NotText() }
            let data = try handle.read(upToCount: limit + 1) ?? Data()
            let hint = readEncoding ? TXTEncoding.hint(for: descriptor) : nil
            return (data.prefix(limit), data.count > limit, hint)
        }
    }

    /// Up to `limit` bytes from the end of `url`, and the file's total size.
    package static func readSuffix(_ url: URL, limit: Int) throws -> (Data, Int64) {
        guard limit >= 0, limit < Int.max, !DatalessFile.isDataless(url.path) else { throw NotText() }
        return try DatalessFile.withoutMaterializing {
            let descriptor = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
            guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            defer { try? handle.close() }
            var status = stat()
            guard fstat(descriptor, &status) == 0, status.st_mode & S_IFMT == S_IFREG,
                  !DatalessFile.isDataless(status), status.st_size >= 0 else { throw NotText() }
            let start = max(0, status.st_size - Int64(limit))
            try handle.seek(toOffset: UInt64(start))
            let data = try handle.read(upToCount: limit) ?? Data()
            return (data, status.st_size)
        }
    }

    /// Decodes UTF-8 (with or without BOM), UTF-16 with a BOM, or falls back to Windows Latin 1. Nil for binary data.
    package static func decode(_ data: Data) -> String? {
        decode(data, txt: nil)
    }

    private static func decode(_ data: Data, txt: TXTEncoding?) -> String? {
        if data.starts(with: [0xFF, 0xFE]) { return String(data: data.dropFirst(2), encoding: .utf16LittleEndian) }
        if data.starts(with: [0xFE, 0xFF]) { return String(data: data.dropFirst(2), encoding: .utf16BigEndian) }
        let sample = data.prefix(8192)
        // Text has no NULs and almost no other control characters (tab, newlines, form feed and escape aside).
        let controls = sample.count { $0 < 0x20 && $0 != 0x09 && $0 != 0x0A && $0 != 0x0C && $0 != 0x0D && $0 != 0x1B }
        if sample.contains(0) || controls * 50 > sample.count { return nil }
        let body = data.starts(with: [0xEF, 0xBB, 0xBF]) ? data.dropFirst(3) : data[...]
        if let txt {
            if let text = txt.decode(body, hasBOM: body.count != data.count) { return text }
        } else {
            // Other preview formats retain the original UTF-8 prefix recovery.
            if let text = String(data: body, encoding: .utf8) { return text }
            for cut in 1...3 where body.count > cut {
                if let text = String(data: body.dropLast(cut), encoding: .utf8) { return text }
            }
        }
        return String(data: body, encoding: .windowsCP1252)
    }

    package static func normalizeNewlines(_ text: String) -> String {
        guard text.contains("\r") else { return text }
        return text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    }

    /// "512 KB" style size for truncation notes.
    package static var limitDescription: String {
        ByteCountFormatter.string(fromByteCount: Int64(limit), countStyle: .binary)
    }
}

private nonisolated struct TXTEncoding {
    let hint: String.Encoding?
    let partial: Bool

    // Foundation may report a Windows code page for the same text. Don't bias detection by language.
    private static let supported: Set<String.Encoding> = {
        let encodings: [CFStringEncodings] = [
            .GB_18030_2000, .GBK_95, .GB_2312_80, .EUC_CN, .dosChineseSimplif,
            .big5, .dosChineseTrad, .shiftJIS, .dosJapanese, .EUC_JP, .EUC_KR, .dosKorean
        ]
        return Set(encodings.map { String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(UInt32($0.rawValue))) })
    }()

    // Read the hint from the same open file. Ignore oversized or conflicting declarations.
    static func hint(for descriptor: Int32) -> String.Encoding? {
        var bytes = [UInt8](repeating: 0, count: 128)
        let size = fgetxattr(descriptor, "com.apple.TextEncoding", &bytes, bytes.count, 0, 0)
        guard size > 0, let value = String(bytes: bytes.prefix(size), encoding: .ascii) else { return nil }
        let fields = value.split(separator: ";", omittingEmptySubsequences: false)
        guard let name = fields.first, !name.isEmpty, fields.count <= 2 else { return nil }
        let cf = CFStringConvertIANACharSetNameToEncoding(String(name) as CFString)
        guard cf != kCFStringEncodingInvalidId, fields.count == 1 || UInt32(fields[1]) == cf else { return nil }
        let encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))
        return supported.contains(encoding) || [.iso2022JP, .utf8, .windowsCP1252].contains(encoding) ? encoding : nil
    }

    func decode(_ data: Data, hasBOM: Bool) -> String? {
        if hasBOM { return decodePrefix(data, as: .utf8) }
        if let hint, let text = decodePrefix(data, as: hint) { return text }

        // ISO-2022-JP uses only ASCII bytes, so its escape sequences must be checked before UTF-8.
        if data.contains(0x1B),
           data.range(of: Data([0x1B, 0x24, 0x42])) != nil || data.range(of: Data([0x1B, 0x24, 0x40])) != nil,
           let text = decodePrefix(data, as: .iso2022JP) { return text }
        if let text = decodePrefix(data, as: .utf8) { return text }
        guard let encoding = detect(in: data) else { return nil }
        return decodePrefix(data, as: encoding)
    }

    private func decodePrefix(_ data: Data, as encoding: String.Encoding) -> String? {
        if let text = String(data: data, encoding: encoding) { return text }
        // Only the preview byte limit can split a character. Never trim a complete file or a whole line.
        guard partial else { return nil }
        for cut in 1...3 where data.count > cut {
            let tail = data.suffix(cut)
            if encoding == .utf8 {
                guard incompleteUTF8(tail) else { continue }
            } else if encoding != .iso2022JP && data[data.endIndex - cut] < 0x80 {
                continue
            }
            if let text = String(data: data.dropLast(cut), encoding: encoding) { return text }
        }
        return nil
    }

    private func incompleteUTF8(_ tail: Data) -> Bool {
        guard let first = tail.first, tail.dropFirst().allSatisfy({ (0x80...0xBF).contains($0) }) else { return false }
        // Exclude overlong sequences, surrogates and values above U+10FFFF.
        if let second = tail.dropFirst().first {
            switch first {
            case 0xE0 where second < 0xA0, 0xED where second >= 0xA0,
                 0xF0 where second < 0x90, 0xF4 where second >= 0x90: return false
            default: break
            }
        }
        switch first {
        case 0xC2...0xDF: return tail.count < 2
        case 0xE0...0xEF: return tail.count < 3
        case 0xF0...0xF4: return tail.count < 4
        default: return false
        }
    }

    private func detect(in data: Data) -> String.Encoding? {
        // Skip ASCII introductions. Only the sample goes through the detector, even on a long line.
        guard let start = data.firstIndex(where: { $0 >= 0x80 }) else { return nil }
        let sample = data[start...].prefix(8192)
        let maySplitCharacter = partial || sample.endIndex < data.endIndex
        for cut in 0...(maySplitCharacter ? 3 : 0) where sample.count > cut {
            var text: NSString?
            var lossy: ObjCBool = false
            let raw = NSString.stringEncoding(for: sample.dropLast(cut), encodingOptions: [.allowLossyKey: false],
                                              convertedString: &text, usedLossyConversion: &lossy)
            let encoding = String.Encoding(rawValue: raw)
            guard !lossy.boolValue, Self.supported.contains(encoding), let decoded = text as String? else { continue }
            // Halfwidth katakana alone can be Windows-1252 symbols such as repeated fractions.
            guard decoded.unicodeScalars.contains(where: {
                $0.value >= 0x80 && !(0xFF66...0xFF9F).contains($0.value) && $0.properties.isAlphabetic
            }) else { return nil }
            return encoding
        }
        return nil
    }
}
