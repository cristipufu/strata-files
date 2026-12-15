import Foundation
import StrataArchiveClient

/// Runs a command-line tool off the main thread, collecting its output, with a timeout and an output cap,
/// and terminating it if the calling task is cancelled.
nonisolated package enum ProcessRunner {
    package enum Output: Sendable {
        /// Preserve the existing stop-on-overflow behavior for readers such as archives and Git.
        case limited(standardError: FileHandle? = nil)
        /// Drain both streams to completion, retaining a bounded prefix of each.
        case diagnostics
    }

    package struct Options: Sendable {
        package let environment: [String: String]
        package let outputLimit: Int
        package let output: Output
        package let workingDirectory: String?

        package init(environment: [String: String] = ["LC_ALL": "en_US.UTF-8", "LANG": "en_US.UTF-8", "PATH": "/usr/bin:/bin"],
                     output: Output = .limited(), outputLimit: Int = ProcessRunner.outputLimit, workingDirectory: String? = nil) {
            self.outputLimit = min(max(outputLimit, 0), ProcessRunner.outputLimit)
            self.environment = environment
            self.output = output
            self.workingDirectory = workingDirectory
        }
    }

    package struct Result: Sendable {
        package var output: Data
        package var status: Int32
        package var timedOut: Bool
        package var terminatedBySignal = false
        package var diagnostics = Data()
        package var diagnosticsTruncated = false
        /// The output went past `outputLimit`; what came stops there.
        package var truncated: Bool
        /// Reading the output failed; what came is incomplete.
        package var failed: Bool

        package init(output: Data, status: Int32, timedOut: Bool, truncated: Bool, failed: Bool = false) {
            self.output = output
            self.status = status
            self.timedOut = timedOut
            self.truncated = truncated
            self.failed = failed
        }
    }

    package static let outputLimit = 64 << 20

    /// Standard input and one more file (descriptor 3 in the child) are optional; the caller keeps both open until this
    /// call returns. Secrets reach the child through them, never its arguments.
    package static func run(_ executable: String, _ arguments: [String], timeout: TimeInterval,
                            standardInput: FileHandle? = nil, file: FileHandle? = nil, options: Options = Options()) async throws -> Result {
        try Task.checkCancellation()
        guard timeout.isFinite, timeout >= 0, timeout * Double(NSEC_PER_SEC) < Double(Int.max) else { throw POSIXError(.EINVAL) }
        let box = ProcessBox()
        let result = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Result, Error>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(with: Swift.Result {
                        try box.run(executable, arguments, timeout: timeout, standardInput: standardInput, file: file, options: options)
                    })
                }
            }
        } onCancel: {
            box.terminate()
        }
        try Task.checkCancellation()
        return result
    }

    /// Runs `executable` on the calling thread while `consume` reads its output as it comes, from the pipe it is given;
    /// the tool's exit status. A `consume` that throws ends the tool, and its error is rethrown once the tool has
    /// exited.
    package static func stream(_ executable: String, _ arguments: [String], standardInput: FileHandle? = nil,
                               file: FileHandle? = nil, consume: (Int32) throws -> Void) throws -> Int32 {
        try ProcessBox().stream(executable, arguments, standardInput: standardInput, file: file, consume: consume)
    }

    /// The child stays unreaped until the same lock that guards signaling clears its PID. Foundation's Process
    /// reaps independently, which cannot provide that guarantee for a delayed SIGKILL.
    private final class ProcessBox: @unchecked Sendable {
        private let lock = NSLock()
        private var pid: pid_t?
        private var timedOut = false
        private var cancelled = false

        func run(_ executable: String, _ arguments: [String], timeout: TimeInterval, standardInput: FileHandle?,
                 file: FileHandle?, options: Options) throws -> Result {
            let errors: (read: Int32, write: Int32)?
            let standardError: Int32?
            switch options.output {
            case .limited(let writer):
                errors = nil
                standardError = writer?.fileDescriptor
            case .diagnostics:
                let pipe = try Pipes.make()
                errors = pipe
                standardError = pipe.write
            }
            defer { if let errors { close(errors.read) } }
            let outputFD: Int32
            do {
                defer { if let errors { close(errors.write) } }
                outputFD = try withExtendedLifetime(options.output) {
                    try start(executable, arguments, standardInput: standardInput, standardError: standardError,
                              file: file, options: options)
                }
            }
            let deadline = DispatchWorkItem { [weak self] in
                guard let self, lock.withLock({ () -> Bool in
                    guard pid != nil else { return false }
                    timedOut = true
                    return true
                }) else { return }
                terminate()
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: deadline)
            defer { deadline.cancel() }
            if let errors {
                defer { close(outputFD) }
                return collect(output: outputFD, errors: errors.read, limit: options.outputLimit)
            }
            let (data, ending) = Pipes.read(outputFD, limit: options.outputLimit)
            // A tool still writing into a pipe nobody reads is ended by SIGPIPE, rather than by the delayed SIGKILL.
            close(outputFD)
            let truncated = ending == .truncated, failed = ending == .failed
            if truncated || failed { terminate() }
            let exit = reap()
            var result = Result(output: data, status: exit.code, timedOut: lock.withLock { timedOut }, truncated: truncated, failed: failed)
            result.terminatedBySignal = exit.signaled
            return result
        }

        func stream(_ executable: String, _ arguments: [String], standardInput: FileHandle?, file: FileHandle?,
                    consume: (Int32) throws -> Void) throws -> Int32 {
            let outputFD = try start(executable, arguments, standardInput: standardInput, file: file)
            let consumed = Swift.Result { try consume(outputFD) }
            close(outputFD)
            if case .failure = consumed { terminate() }
            let exit = reap()
            try consumed.get()
            return exit.code
        }

        private func start(_ executable: String, _ arguments: [String], standardInput: FileHandle?, standardError: Int32? = nil,
                           file: FileHandle?, options: Options = Options()) throws -> Int32 {
            // Stop can arrive on the main thread. Never make cancellation wait on the executable's disk or spawn.
            let child = try launch(executable, arguments, standardInput: standardInput, standardError: standardError,
                                   file: file, options: options)
            let stopped = lock.withLock {
                pid = child.pid
                return cancelled
            }
            if stopped { terminate() }
            return child.output
        }

        private typealias Exit = (code: Int32, signaled: Bool)

        private func collect(output: Int32, errors: Int32, limit: Int) -> Result {
            var streams = DiagnosticStreams(output: output, errors: errors, limit: limit)
            let exit: Exit
            do {
                while true {
                    if let ended = tryReap() {
                        exit = ended
                        break
                    }
                    try streams.readAvailable()
                }
                // A background descendant may keep a pipe open long after the child has exited.
                try streams.finish()
            } catch {
                terminate()
                return Result(output: Data(), status: reap().code, timedOut: lock.withLock { timedOut },
                              truncated: false, failed: true)
            }
            var result = Result(output: streams.output.bytes, status: exit.code, timedOut: lock.withLock { timedOut },
                                truncated: streams.output.truncated)
            result.terminatedBySignal = exit.signaled
            result.diagnostics = streams.errors.bytes
            result.diagnosticsTruncated = streams.errors.truncated
            return result
        }

        private func reap() -> Exit {
            while true {
                if let exit = tryReap() { return exit }
                usleep(1000)
            }
        }

        /// Reap and clear the PID under the signaling lock, even when a pipe closes early or remains open.
        private func tryReap() -> Exit? {
            var status: Int32 = 0
            let ended = lock.withLock { () -> Bool in
                guard let pid else { status = -1; return true }
                let waited = waitpid(pid, &status, WNOHANG)
                if waited == 0 || (waited < 0 && errno == EINTR) { return false }
                if waited < 0 { status = -1 }
                self.pid = nil
                return true
            }
            guard ended else { return nil }
            guard status >= 0 else { return (-1, false) }
            let signal = status & 0x7f
            return signal == 0 ? ((status >> 8) & 0xff, false) : (signal, true)
        }

        /// Ends the process group. A read still in progress goes on until the pipe closes, so output already written is
        /// kept.
        func terminate() {
            let child = lock.withLock { () -> pid_t? in
                cancelled = true
                guard let pid else { return nil }
                _ = kill(-pid, SIGTERM)
                return pid
            }
            guard let child else { return }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.2) { [weak self] in
                guard let self else { return }
                self.lock.withLock {
                    guard self.pid == child else { return }
                    _ = kill(-child, SIGKILL)
                }
            }
        }

        /// A separate process group lets cancellation stop decompressors too. Only stdout, the given standard input
        /// (else /dev/null) and explicitly supplied descriptors are inherited.
        private func launch(_ executable: String, _ arguments: [String], standardInput: FileHandle?, standardError: Int32?,
                            file: FileHandle?, options: Options) throws -> (pid: pid_t, output: Int32) {
            let output = try Pipes.make()
            var succeeded = false
            defer {
                close(output.write)
                if !succeeded { close(output.read) }
            }
            var actions: posix_spawn_file_actions_t?
            var attributes: posix_spawnattr_t?
            func checked(_ code: Int32) throws {
                if code != 0 { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
            }
            try checked(posix_spawn_file_actions_init(&actions))
            defer { posix_spawn_file_actions_destroy(&actions) }
            try checked(posix_spawnattr_init(&attributes))
            defer { posix_spawnattr_destroy(&attributes) }
            // Darwin leaves FD_CLOEXEC set for dup2(fd, fd), so each source is a distinct descriptor above the targets.
            var sources: [Int32] = []
            defer { sources.forEach { close($0) } }
            func place(_ fd: Int32, at target: Int32) throws {
                let source = fcntl(fd, F_DUPFD_CLOEXEC, 4)
                guard source >= 0 else { throw POSIXError(.EBADF) }
                sources.append(source)
                try checked(posix_spawn_file_actions_adddup2(&actions, source, target))
            }
            if let directory = options.workingDirectory {
                guard directory.hasPrefix("/"), !directory.utf8.contains(0) else { throw POSIXError(.EINVAL) }
                try checked(posix_spawn_file_actions_addchdir(&actions, directory))
            }
            try place(output.write, at: STDOUT_FILENO)
            if let standardInput { try place(standardInput.fileDescriptor, at: STDIN_FILENO) }
            else { try checked(posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)) }
            if let standardError { try place(standardError, at: STDERR_FILENO) }
            else { try checked(posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)) }
            if let file { try place(file.fileDescriptor, at: 3) }
            // Spawned from a Dispatch thread, which blocks asynchronous signals, the tool would inherit that mask and
            // never see the SIGTERM that lets it stop cleanly. It starts with none blocked and every one at its default.
            var none = sigset_t(), all = sigset_t()
            sigemptyset(&none)
            sigfillset(&all)
            try checked(posix_spawnattr_setsigmask(&attributes, &none))
            try checked(posix_spawnattr_setsigdefault(&attributes, &all))
            try checked(posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETPGROUP
                                                                    | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF)))
            try checked(posix_spawnattr_setpgroup(&attributes, 0))
            var child: pid_t = 0
            try Self.cStrings([executable] + arguments) { argv in
                try Self.cStrings(options.environment.map { "\($0.key)=\($0.value)" }) { environment in
                    guard !lock.withLock({ cancelled }) else { throw CancellationError() }
                    try checked(posix_spawn(&child, executable, &actions, &attributes, argv, environment))
                }
            }
            succeeded = true
            return (child, output.read)
        }

        private static func cStrings<T>(_ values: [String], _ body: (UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) throws -> T) throws -> T {
            var pointers: [UnsafeMutablePointer<CChar>?] = []
            defer { pointers.forEach { free($0) } }
            for value in values {
                guard !value.utf8.contains(0) else { throw POSIXError(.EINVAL) }
                guard let pointer = strdup(value) else { throw POSIXError(.ENOMEM) }
                pointers.append(pointer)
            }
            pointers.append(nil)
            return try pointers.withUnsafeMutableBufferPointer { buffer in
                guard let start = buffer.baseAddress else { throw POSIXError(.ENOMEM) }
                return try body(start)
            }
        }
    }
}
