import Foundation
import StrataArchives

/// The two paths are always separate arguments. The template is never handed to a shell.
nonisolated struct FileComparisonTool {
    static let presets = [
        "open -a Kaleidoscope {left} {right}",
        "open -a 'Beyond Compare' {left} {right}",
        "open -a 'Araxis Merge' {left} {right}",
        "open -a DeltaWalker {left} {right}",
        "opendiff {left} {right}",
        "code --diff {left} {right}",
        "meld {left} {right}",
    ]

    enum Failure: LocalizedError {
        case template, unavailable(String), exit(Int32)

        var errorDescription: String? {
            switch self {
            case .template: String(localized: "Use {left} and {right} as separate command arguments.")
            case .unavailable(let tool): String(localized: "Comparison tool not found: \(tool)")
            case .exit(let status): String(localized: "The comparison tool exited with status \(status).")
            }
        }
    }

    let executable: String
    let arguments: [String]

    init(template: String, left: URL, right: URL) throws {
        let tokens = try Self.tokens(template)
        guard let program = tokens.first, !program.isEmpty, !program.contains("{"),
              tokens.dropFirst().contains("{left}"), tokens.dropFirst().contains("{right}")
        else { throw Failure.template }
        executable = program
        arguments = tokens.dropFirst().map { word in
            switch word {
            case "{left}": left.path
            case "{right}": right.path
            default: word
            }
        }
    }

    @concurrent func run() async throws -> String {
        let search = ["/usr/bin", "/bin", "/opt/homebrew/bin", "/usr/local/bin"]
        let paths = executable.hasPrefix("/") ? [executable] : search.map { $0 + "/" + executable }
        guard executable.hasPrefix("/") || !executable.contains("/"),
              let path = paths.first(where: { FileManager.default.isExecutableFile(atPath: $0) })
        else { throw Failure.unavailable(executable) }
        let result = try await ProcessRunner.run(path, arguments, timeout: 120)
        try Task.checkCancellation()
        guard !result.timedOut else { throw POSIXError(.ETIMEDOUT) }
        guard !result.failed, !result.truncated else { throw POSIXError(.EIO) }
        // POSIX diff returns 1 for an ordinary difference.
        guard result.status == 0 || (path == "/usr/bin/diff" && result.status == 1) else { throw Failure.exit(result.status) }
        return String(decoding: result.output.prefix(16_384), as: UTF8.self)
    }

    private static func tokens(_ text: String) throws -> [String] {
        var words: [String] = [], word = ""
        var quote: Character?, escaped = false, started = false
        for character in text {
            if character.isNewline || character == "\0" { throw Failure.template }
            if escaped {
                word.append(character)
                escaped = false
            } else if character == "\\" && quote != "'" {
                escaped = true
                started = true
            } else if let delimiter = quote {
                if character == delimiter { quote = nil } else { word.append(character) }
            } else if character == "'" || character == "\"" {
                quote = character
                started = true
            } else if character.isWhitespace {
                if started { words.append(word); word = ""; started = false }
            } else {
                word.append(character)
                started = true
            }
        }
        guard quote == nil, !escaped else { throw Failure.template }
        if started { words.append(word) }
        return words
    }
}
