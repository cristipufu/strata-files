import Foundation
import StrataArchives

/// Absolute paths are always separate argv elements. A selection is never split into multiple launches.
nonisolated package struct ActionInvocation: Sendable, Equatable {
    /// Leave space for the executable, environment, argument pointers and a script's interpreter.
    static let maximumArgumentBytes = 128 << 10
    let executable: String
    let arguments: [String]
    let isShortcut: Bool
    package let count: Int

    init(target: CustomAction.Target, paths: [String]) throws {
        guard !paths.isEmpty else { throw ActionError.selection }
        guard paths.count <= CustomAction.maximumItems else { throw ActionError.tooMany }
        guard paths.allSatisfy(CustomAction.validPath) else { throw ActionError.selection }
        count = paths.count
        switch target {
        case .tool(let tool):
            guard CustomAction.validPath(tool.resolvedPath) else { throw ActionError.tool }
            executable = tool.resolvedPath
            arguments = paths
            isShortcut = false
        case .shortcut(let shortcut):
            executable = ActionShortcuts.executable
            arguments = ["run", shortcut.id.uuidString, "--input-path"] + paths
            isShortcut = true
        }
        let bytes = arguments.reduce(0) { $0 + $1.utf8.count + 1 }
        guard bytes <= Self.maximumArgumentBytes else { throw ActionError.tooMany }
    }
}

nonisolated package struct ActionReport: Sendable {
    static let maximumBytes = 16 << 10
    package let failure: ActionError?
    package let details: String?

    package init(failure: ActionError? = nil, details: String? = nil) {
        self.failure = failure
        self.details = details
    }

    init(_ result: ProcessRunner.Result, shortcut: Bool) {
        if result.timedOut { failure = .timedOut }
        else if result.failed || result.status < 0 { failure = .failed }
        else if result.terminatedBySignal { failure = .signal(Int(result.status)) }
        else if result.status != 0 { failure = .exit(Int(result.status)) }
        else { failure = nil }

        let output = shortcut ? nil : Self.text(result.output, truncated: result.truncated)
        let diagnostics = Self.text(result.diagnostics, truncated: result.diagnosticsTruncated)
        let parts = [output, diagnostics].compactMap { $0 }
        details = parts.isEmpty ? nil : parts.joined(separator: "\n\n")
    }

    private static func text(_ bytes: Data, truncated: Bool) -> String? {
        guard !bytes.isEmpty else { return nil }
        var end = min(bytes.count, maximumBytes)
        let incomplete = truncated || end != bytes.count
        // A bounded prefix may end in the middle of one UTF-8 scalar.
        let minimum = incomplete ? max(1, end - 3) : end
        while end >= minimum {
            if let text = String(data: bytes.prefix(end), encoding: .utf8) {
                guard text.unicodeScalars.allSatisfy({ $0.value >= 32 || $0 == "\n" || $0 == "\r" || $0 == "\t" }) else { return nil }
                return incomplete ? text + "\n" + String(localized: "Output truncated") : text
            }
            end -= 1
        }
        return nil
    }
}

package nonisolated struct ActionRunner: Sendable {
    private static let executionTimeout: TimeInterval = 5 * 60
    package typealias Run = @Sendable (ActionInvocation) async throws -> ActionReport
    package let run: Run
    package init(run: @escaping Run) { self.run = run }

    package static let unavailable = Self { _ in throw ActionError.failed }
    package static let system = Self(run: execute)

    static func options(home: String, temporary: String) -> ProcessRunner.Options {
        let environment = ["HOME": home, "TMPDIR": temporary, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                           "LANG": "en_US.UTF-8", "LC_ALL": "en_US.UTF-8"]
        return ProcessRunner.Options(environment: environment, output: .diagnostics, outputLimit: ActionReport.maximumBytes,
                                     workingDirectory: home)
    }

    @concurrent private static func execute(_ invocation: ActionInvocation) async throws -> ActionReport {
        try Task.checkCancellation()
        let options = Self.options(home: NSHomeDirectory(), temporary: NSTemporaryDirectory())
        do {
            let result = try await ProcessRunner.run(invocation.executable, invocation.arguments, timeout: executionTimeout, options: options)
            return ActionReport(result, shortcut: invocation.isShortcut)
        } catch let error as POSIXError {
            if error.code == .E2BIG { throw ActionError.tooMany }
            throw invocation.isShortcut ? ActionError.shortcut : ActionError.toolFailure(error.code)
        }
    }
}
