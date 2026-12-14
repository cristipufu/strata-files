import Foundation
import StrataSupport

struct CommandLineInstallation {
    enum Outcome: Equatable {
        case installed
        case alreadyInstalled
        case occupied
        case administratorCommand(String)
    }

    let app: URL
    let directory: URL

    func install() throws -> Outcome {
        let tool = StrataCommandLine.executable(in: app).path
        let link = directory.appending(path: StrataCommandLine.name, directoryHint: .notDirectory).path
        // Create exclusively. Even a dangling link may belong to a different tool.
        if symlink(tool, link) == 0 { return .installed }
        let error = errno
        switch error {
        case EEXIST:
            let existing = try? FileManager.default.destinationOfSymbolicLink(atPath: link)
            return existing == tool ? .alreadyInstalled : .occupied
        case EACCES, ENOENT:
            // Target the parent so an existing directory named after the command cannot receive a nested link.
            let folder = ShellQuote.quote(directory.path)
            let executable = ShellQuote.quote(tool)
            return .administratorCommand("sudo /bin/mkdir -p \(folder) && sudo /bin/ln -s \(executable) \(folder)/")
        default:
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(error))
        }
    }
}
