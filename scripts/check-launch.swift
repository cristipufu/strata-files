// Run only on a fresh hosted Mac. Strata uses the login session's preferences and keychain.
import AppKit
import CoreServices

func fail(_ reason: String) -> Never {
    FileHandle.standardError.write(Data("Launch check failed: \(reason)\n".utf8))
    exit(1)
}

guard ProcessInfo.processInfo.environment["RUNNER_ENVIRONMENT"] == "github-hosted",
      CommandLine.arguments.count == 2 else { fail("requires a GitHub-hosted Mac and an unpacked app") }

let url = URL(filePath: CommandLine.arguments[1], directoryHint: .isDirectory)
guard let bundle = Bundle(url: url), bundle.bundleIdentifier == "dev.strata.app", let executable = bundle.executableURL else {
    fail("expected Strata.app")
}

func wait(until condition: () -> Bool, timeout: TimeInterval) -> Bool {
    let end = ProcessInfo.processInfo.systemUptime + timeout
    while !condition() {
        guard ProcessInfo.processInfo.systemUptime < end else { return false }
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
    }
    return true
}

// Query this bundle directly. Launch Services can leave apps in a temporary directory out of its global list.
func acceptsArchive(_ suffix: String, in app: URL) throws -> Bool {
    let file = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).\(suffix)")
    try Data().write(to: file, options: .withoutOverwriting)
    defer { try? FileManager.default.removeItem(at: file) }
    var accepts: DarwinBoolean = false
    let status = LSCanURLAcceptURL(file as CFURL, app as CFURL, .viewer, .acceptDefault, &accepts)
    return status == noErr && accepts.boolValue
}

NSApplication.shared.setActivationPolicy(.prohibited)
for suffix in ["zip", "rar", "7z", "tar", "tgz", "tbz", "tbz2", "txz", "tlz",
               "tar.gz", "tar.bz2", "tar.xz", "tar.lz", "tar.lzma", "tar.Z"] {
    guard try acceptsArchive(suffix, in: url) else { fail("Launch Services did not accept Strata as a viewer for .\(suffix)") }
}
// Start this executable directly so another copy can never receive the request.
let process = Process()
process.executableURL = executable
process.arguments = ["-welcomeShown", "YES", "-reopenWindows", "NO", "-SUEnableAutomaticChecks", "NO"]
try process.run()
let launched = wait(until: {
    !process.isRunning || NSRunningApplication(processIdentifier: process.processIdentifier)?.isFinishedLaunching == true
}, timeout: 45)
guard launched, process.isRunning, let app = NSRunningApplication(processIdentifier: process.processIdentifier) else {
    if process.isRunning { process.terminate() }
    fail("the packaged app did not finish launching")
}

// Let AppKit complete the first window layout and toolbar validation.
RunLoop.current.run(until: Date(timeIntervalSinceNow: 3))
guard process.isRunning, app.terminate(), wait(until: { !process.isRunning }, timeout: 20) else {
    if process.isRunning { process.terminate() }
    fail("the app exited early or did not quit on request")
}
guard process.terminationReason == .exit, process.terminationStatus == 0 else {
    fail("abnormal termination (\(process.terminationStatus))")
}
print("Strata launched and quit normally on \(ProcessInfo.processInfo.operatingSystemVersionString).")
