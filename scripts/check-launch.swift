// Run only on a fresh hosted Mac. Strata Files uses the login session's preferences and keychain.
import AppKit
import CoreServices

struct LaunchFailure: Error, CustomStringConvertible {
    let description: String
}

func fail(_ reason: String) -> Never {
    try? FileHandle.standardError.write(contentsOf: Data("Launch check failed: \(reason)\n".utf8))
    exit(1)
}

guard ProcessInfo.processInfo.environment["RUNNER_ENVIRONMENT"] == "github-hosted",
      CommandLine.arguments.count == 2 else { fail("requires a GitHub-hosted Mac and an unpacked app") }

let url = URL(filePath: CommandLine.arguments[1], directoryHint: .isDirectory)
let appIdentifier = "dev.strata.app"
guard let bundle = Bundle(url: url), bundle.bundleIdentifier == appIdentifier,
      bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String == "Strata Files",
      let executable = bundle.executableURL, executable.lastPathComponent == "Strata Files" else {
    fail("expected Strata Files.app")
}

func wait(until condition: () -> Bool, timeout: TimeInterval) -> Bool {
    let end = ProcessInfo.processInfo.systemUptime + timeout
    while !condition() {
        guard ProcessInfo.processInfo.systemUptime < end else { return false }
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
    }
    return true
}

// AppKit can catch an exception and log the first throw only in the unified log. Include those
// records in the output checked by run-test-check.py, even when the process exits normally.
func reportNativeDiagnostics(for pid: pid_t, since start: TimeInterval) throws {
    let seconds = Int(ceil(ProcessInfo.processInfo.systemUptime - start)) + 1
    let predicate = """
        processID == \(pid) AND
        (category == "HIExceptions" OR
         (subsystem == "com.apple.AppKit" AND category == "General" AND (messageType == error OR messageType == fault)) OR
         eventMessage CONTAINS "NSOutlineView error" OR eventMessage CONTAINS "FAULT: NSOutlineView:" OR
         eventMessage CONTAINS[c] "uncaught exception" OR eventMessage CONTAINS[c] "assertion failure")
        """
    let log = Process()
    log.executableURL = URL(filePath: "/usr/bin/log")
    log.arguments = ["show", "--last", "\(seconds)s", "--style", "compact", "--predicate", predicate]
    try log.run()
    log.waitUntilExit()
    guard log.terminationReason == .exit, log.terminationStatus == 0 else {
        throw LaunchFailure(description: "could not read the launch log for Strata Files[\(pid)]")
    }
}

func launchProblem(_ process: Process) -> String? {
    let launched = wait(until: {
        !process.isRunning || NSRunningApplication(processIdentifier: process.processIdentifier)?.isFinishedLaunching == true
    }, timeout: 45)
    guard launched, process.isRunning, let app = NSRunningApplication(processIdentifier: process.processIdentifier) else {
        return "the packaged app did not finish launching"
    }

    // AppKit can report a completed launch while Swift tasks on the main queue are stuck.
    // On a fresh runner only the upload restoration task creates this folder.
    let jobs = URL.applicationSupportDirectory.appending(path: "dev.strata.app/UploadJobs", directoryHint: .isDirectory)
    let restored = wait(until: {
        var info = stat()
        return !process.isRunning || (lstat(jobs.path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR)
    }, timeout: 20)
    guard restored, process.isRunning else { return "the launch task did not open the upload queue in Application Support" }

    // Let AppKit complete the first window layout and toolbar validation.
    RunLoop.current.run(until: Date(timeIntervalSinceNow: 3))
    guard process.isRunning, app.terminate(), wait(until: { !process.isRunning }, timeout: 20) else {
        return "the app exited early or did not quit on request"
    }
    guard process.terminationReason == .exit, process.terminationStatus == 0 else {
        return "abnormal termination (\(process.terminationStatus))"
    }
    return nil
}

func launchOptions(restoring session: Data?) -> [String] {
    var options = ["-welcomeShown", "YES", "-reopenWindows", session == nil ? "NO" : "YES", "-SUEnableAutomaticChecks", "NO"]
    if let session {
        // The argument domain parses an OpenStep data literal as the Data WindowSession reads.
        options += ["-lastSession", "<" + session.map { String(format: "%02x", $0) }.joined() + ">"]
    }
    return options
}

// Start this executable directly so another copy can never receive the request.
func checkLaunch(of executable: URL, scenario: String, restoring session: Data? = nil, arguments: [String] = []) throws {
    let process = Process()
    process.executableURL = executable
    process.arguments = launchOptions(restoring: session) + arguments
    let start = ProcessInfo.processInfo.systemUptime
    try process.run()
    let context = "\(scenario) in Strata Files[\(process.processIdentifier)]"
    print("Checking \(context)")
    let problem = launchProblem(process)
    if process.isRunning { process.terminate() }
    try reportNativeDiagnostics(for: process.processIdentifier, since: start)
    if let problem { throw LaunchFailure(description: "\(context) — \(problem)") }
}

func populate(_ folder: URL, count: Int) throws {
    for index in 0..<count {
        try Data("test".utf8).write(to: folder.appending(path: "item-\(index).txt"), options: .withoutOverwriting)
    }
}

func sessionData(showing folder: URL, background: URL) throws -> Data {
    let tab: [String: Any] = ["path": background.path, "mode": 0]
    let window: [String: Any] = ["name": "", "tabs": [[folder.path]], "paneTabs": [[["after": [tab]]]]]
    return try JSONSerialization.data(withJSONObject: [window])
}

// Check what the app wrote on quit. A launch that silently fell back to the default folder misses the regression.
func savedBackgroundTab(_ expected: URL, in data: Data?) -> Bool {
    guard let data,
          let session = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
          let panes = session.first?["paneTabs"] as? [[[String: Any]]],
          let tabs = panes.first?.first?["after"] as? [[String: Any]],
          let path = tabs.first?["path"] as? String else { return false }
    return URL(filePath: path).resolvingSymlinksInPath().path == expected.resolvingSymlinksInPath().path
}

func checkRestoredTab(of executable: URL, showing folder: URL) throws {
    let background = folder.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: background, withIntermediateDirectories: false)
    try populate(background, count: 1_510)
    let session = try sessionData(showing: folder, background: background)
    try checkLaunch(of: executable, scenario: "a restored background List tab", restoring: session, arguments: [
        "-viewMode", "0", "-showHiddenFiles", "YES", "-dockSearch", "NO", "-indexesFiles", "NO",
    ])
    guard wait(until: {
        let data = UserDefaults.standard.persistentDomain(forName: appIdentifier)?["lastSession"] as? Data
        return savedBackgroundTab(background, in: data)
    }, timeout: 5) else {
        throw LaunchFailure(description: "the restored background tab was missing from the session saved at quit")
    }
}

func checkFolderPresentations(of executable: URL) throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    // One file beyond DirectoryEnumeration's first batch exercises insertion during the initial layout.
    let firstBatchSize = 256
    try populate(folder, count: firstBatchSize + 1)

    // Keep the order of BrowserViewMode's saved values.
    let modes = ["List", "Icons", "Columns", "Disk Usage", "Gallery"]
    for (mode, name) in modes.enumerated() {
        for tree in [false, true] {
            try checkLaunch(of: executable, scenario: "\(name) with \(tree ? "Folders" : "Places")", arguments: [
                "-newWindowLocation", "custom", "-customWindowFolder", folder.path,
                "-viewMode", String(mode), "-sidebarShowsTree", tree ? "YES" : "NO",
                "-dockSearch", "NO", "-indexesFiles", "NO",
            ])
        }
    }
    try checkRestoredTab(of: executable, showing: folder)
}

// Query this bundle directly. Launch Services can leave apps in a temporary directory out of its global list.
func accepts(_ item: URL, in app: URL, roles: LSRolesMask) throws -> Bool {
    var supported: DarwinBoolean = false
    let status = LSCanURLAcceptURL(item as CFURL, app as CFURL, roles, .acceptDefault, &supported)
    guard status == noErr else { throw LaunchFailure(description: "Launch Services query failed (\(status))") }
    return supported.boolValue
}

func acceptsArchive(_ suffix: String, in app: URL) throws -> Bool {
    let file = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).\(suffix)")
    try Data().write(to: file, options: .withoutOverwriting)
    defer { try? FileManager.default.removeItem(at: file) }
    return try accepts(file, in: app, roles: .viewer)
}

do {
    NSApplication.shared.setActivationPolicy(.prohibited)
    for (scheme, expected) in [("stratafiles", true), ("strata", false)] {
        guard let link = URL(string: "\(scheme)://recents"), try accepts(link, in: url, roles: .all) == expected else {
            fail("unexpected Launch Services registration for \(scheme) links")
        }
    }
    for suffix in ["zip", "rar", "7z", "tar", "tgz", "tbz", "tbz2", "txz", "tlz",
                   "tar.gz", "tar.bz2", "tar.xz", "tar.lz", "tar.lzma", "tar.Z"] {
        guard try acceptsArchive(suffix, in: url) else { fail("Launch Services did not accept Strata Files as a viewer for .\(suffix)") }
    }
    try checkLaunch(of: executable, scenario: "the default window")
    try checkFolderPresentations(of: executable)
    print("Strata Files launched and quit normally on \(ProcessInfo.processInfo.operatingSystemVersionString).")
} catch {
    fail(String(describing: error))
}
