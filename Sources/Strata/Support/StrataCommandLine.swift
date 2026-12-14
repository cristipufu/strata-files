import Foundation

/// The command installed by Settings also presents password prompts for SSH.
package nonisolated enum StrataCommandLine {
    package static let name = "stratafiles"

    package static func executable(in app: URL) -> URL {
        app.appending(path: "Contents/Helpers/\(name)", directoryHint: .notDirectory)
    }
}
