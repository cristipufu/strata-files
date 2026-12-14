import AppKit
import StrataSupport

// Started by ssh as SSH_ASKPASS while Strata connects to a server: a dialog, not the command line.
let environment = ProcessInfo.processInfo.environment
if environment["STRATA_ASKPASS"] == "1" {
    MainActor.assumeIsolated {
        runAskpass(prompt: CommandLine.arguments.dropFirst().joined(separator: " "), environment: environment)
    }
}

let command = StrataCommandLine.name
let usage = """
usage: \(command) [path …]
       \(command) -s <query> [-i <folder>]
       \(command) -w <workspace>

  path             folders open in a window; files are shown selected in their folder
  -s, --search     search the index (ext:pdf, kind:image, size:>10mb, modified:<7d, in:~/Documents …)
  -i, --in         limit the search to a folder
  -w, --workspace  open a saved workspace (Window ▸ Workspaces), by name
"""

let bundleID = "dev.strata.app"
var arguments = Array(CommandLine.arguments.dropFirst())
var query: String?
var scope: String?
var workspace: String?
var paths: [String] = []

func writeError(_ message: String) {
    _ = fcntl(STDERR_FILENO, F_SETNOSIGPIPE, 1)
    try? FileHandle.standardError.write(contentsOf: Data(message.utf8))
}

while !arguments.isEmpty {
    let argument = arguments.removeFirst()
    switch argument {
    case "-h", "--help":
        print(usage)
        exit(0)
    case "-s", "--search":
        guard !arguments.isEmpty else { writeError(usage); exit(2) }
        query = arguments.removeFirst()
    case "-w", "--workspace":
        guard !arguments.isEmpty else { writeError(usage); exit(2) }
        workspace = arguments.removeFirst()
    case "-i", "--in":
        guard !arguments.isEmpty else { writeError(usage); exit(2) }
        scope = arguments.removeFirst()
    case "--":
        paths.append(contentsOf: arguments)
        arguments.removeAll()
    default:
        paths.append(argument)
    }
}

// A workspace opens on its own: it doesn't mix with a search or paths.
if (workspace != nil && (query != nil || scope != nil || !paths.isEmpty))
    || (scope != nil && query == nil)
    || (query != nil && !paths.isEmpty) {
    writeError(usage)
    exit(2)
}

let currentDirectory = FileManager.default.currentDirectoryPath
let cwd = URL(fileURLWithPath: currentDirectory.isEmpty ? "/" : currentDirectory, isDirectory: true)
func absolute(_ path: String) -> URL {
    let expanded = (path as NSString).expandingTildeInPath
    guard !expanded.isEmpty else {
        writeError("\(command): : no such file or directory\n")
        exit(1)
    }
    return TypedPath.location(of: expanded, in: cwd)
}

guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
    writeError("\(command): Strata Files.app isn't installed\n")
    exit(1)
}

let link: URL?
if let workspace {
    link = StrataLink.workspace(named: workspace)
} else if let query {
    link = StrataLink.search(query, in: scope.map(absolute))
} else {
    let files = (paths.isEmpty ? ["."] : paths).map(absolute)
    for url in files where !FileManager.default.fileExists(atPath: url.path) {
        writeError("\(command): \(url.path): no such file or directory\n")
        exit(1)
    }
    link = StrataLink.open(files)
}
guard let target = link else { writeError(usage); exit(2) }

let configuration = NSWorkspace.OpenConfiguration()
configuration.activates = true
NSWorkspace.shared.open([target], withApplicationAt: app, configuration: configuration) { _, error in
    if let error {
        writeError("\(command): \(error.localizedDescription)\n")
        exit(1)
    }
    exit(0)
}
dispatchMain()
