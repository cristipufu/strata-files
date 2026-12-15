import CryptoKit
import Foundation
import StrataFiles
import StrataArchives

package nonisolated struct ActionTargets: Sendable {
    package let inspect: @Sendable (URL) async throws -> CustomAction.Tool
    package let shortcuts: @Sendable () async throws -> [CustomAction.Shortcut]

    package init(inspect: @escaping @Sendable (URL) async throws -> CustomAction.Tool,
                 shortcuts: @escaping @Sendable () async throws -> [CustomAction.Shortcut]) {
        self.inspect = inspect
        self.shortcuts = shortcuts
    }

    package static let unavailable = Self(inspect: { _ in throw ActionError.tool }, shortcuts: { throw ActionError.shortcut })

    package static let system = Self(inspect: ActionTool.inspect, shortcuts: ActionShortcuts.list)

    /// Labels are presentation only. Re-resolve the chosen link or the exact Shortcut identifier.
    package func verify(_ target: CustomAction.Target) async throws -> CustomAction.Target {
        try Task.checkCancellation()
        switch target {
        case .tool(let saved):
            let actual = try await inspect(URL(filePath: saved.path, directoryHint: .notDirectory))
            guard saved.matches(actual) else { throw ActionError.changed }
            return .tool(actual)
        case .shortcut(let saved):
            guard let actual = try await shortcuts().first(where: { $0.id == saved.id }) else { throw ActionError.shortcut }
            return .shortcut(actual)
        }
    }
}

nonisolated enum ActionTool {
    static func inspect(_ url: URL) async throws -> CustomAction.Tool {
        guard CustomAction.validLocalURL(url) else { throw ActionError.tool }
        let result = await OwnThread.runUnlessCancelled(checking: { cancelled in
            Result { try DatalessFile.withoutMaterializing { try read(url.path, cancelled: cancelled) } }
        })
        guard let result else { throw CancellationError() }
        do { return try result.get() }
        catch let error as POSIXError { throw ActionError.toolFailure(error.code) }
    }

    private static func resolve(_ path: String) throws -> String {
        guard let resolved = realpath(path, nil) else { throw ActionError.toolFailure(POSIXErrorCode(rawValue: errno)) }
        defer { free(resolved) }
        guard let value = String(validatingCString: resolved), CustomAction.validPath(value) else { throw ActionError.tool }
        return value
    }

    private static func read(_ path: String, cancelled: () -> Bool) throws -> CustomAction.Tool {
        let resolved = try resolve(path)
        let file = try ChosenFile(URL(filePath: resolved, directoryHint: .notDirectory), resolveParent: false)
        let digest = try file.withParent { parent, name, info in
            guard info.st_mode & S_IFMT == S_IFREG, !DatalessFile.isDataless(info) else { throw ActionError.tool }
            guard faccessat(parent, name, X_OK, 0) == 0 else { throw ActionError.toolFailure(POSIXErrorCode(rawValue: errno)) }
            let fd = openat(parent, name, O_NOFOLLOW | O_RDONLY | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { throw ActionError.toolFailure(POSIXErrorCode(rawValue: errno)) }
            defer { close(fd) }
            var disk = statfs(), opened = stat()
            guard fstatfs(fd, &disk) == 0, disk.f_flags & UInt32(MNT_LOCAL) != 0,
                  fstat(fd, &opened) == 0, FileIdentity.from(opened) == file.identity else { throw ActionError.tool }
            let digest = try hash(fd, size: opened.st_size, cancelled: cancelled)
            var final = stat()
            guard fstat(fd, &final) == 0, final.st_size == opened.st_size,
                  final.st_ctimespec.tv_sec == opened.st_ctimespec.tv_sec,
                  final.st_ctimespec.tv_nsec == opened.st_ctimespec.tv_nsec else { throw ActionError.tool }
            return digest
        }
        guard try resolve(path).utf8.elementsEqual(resolved.utf8), FileIdentity.read(resolved) == file.identity else {
            throw ActionError.tool
        }
        return CustomAction.Tool(path: path, resolvedPath: resolved, digest: digest)
    }

    private static func hash(_ fd: Int32, size: off_t, cancelled: () -> Bool) throws -> Data {
        var sha = SHA256()
        var buffer = [UInt8](repeating: 0, count: 64 << 10)
        var remaining = size
        guard remaining > 0 else { throw ActionError.tool }
        while remaining > 0 {
            if cancelled() { throw CancellationError() }
            let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if count < 0 && errno == EINTR { continue }
            guard count > 0, count <= remaining else { throw ActionError.tool }
            if remaining == size, !hasExecutableHeader(buffer.prefix(count)) { throw ActionError.tool }
            buffer.withUnsafeBytes { sha.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0.prefix(count))) }
            remaining -= off_t(count)
        }
        return Data(sha.finalize())
    }

    private static func hasExecutableHeader(_ bytes: ArraySlice<UInt8>) -> Bool {
        guard bytes.count >= 4 else { return false }
        if bytes.starts(with: "#!".utf8) {
            let interpreter = bytes.dropFirst(2).drop { $0 == 32 || $0 == 9 }.prefix { $0 > 32 }
            return interpreter.first == UInt8(ascii: "/") && interpreter.count > 1
        }
        let magic = bytes.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        switch magic {
        case 0xfeedfacf, 0xcffaedfe, 0xcafebabe, 0xbebafeca, 0xcafebabf, 0xbfbafeca: return true
        default: return false
        }
    }
}

nonisolated enum ActionShortcuts {
    static let executable = "/usr/bin/shortcuts"
    private static let maximumBytes = 1 << 20
    private static let listingTimeout: TimeInterval = 15

    @concurrent static func list() async throws -> [CustomAction.Shortcut] {
        do {
            let result = try await ProcessRunner.run(executable, ["list", "--show-identifiers"], timeout: listingTimeout,
                                                     options: .init(output: .diagnostics, outputLimit: maximumBytes))
            guard result.status == 0, !result.terminatedBySignal, !result.timedOut, !result.failed, !result.truncated else {
                throw ActionError.shortcut
            }
            return try parse(result.output)
        } catch {
            try Task.checkCancellation()
            throw ActionError.shortcut
        }
    }

    static func parse(_ output: Data) throws -> [CustomAction.Shortcut] {
        guard output.count <= maximumBytes, let text = String(data: output, encoding: .utf8) else { throw ActionError.shortcut }
        var seen = Set<UUID>()
        var shortcuts: [CustomAction.Shortcut] = []
        for line in text.split(whereSeparator: \.isNewline) {
            guard let start = line.lastIndex(of: "("), line.last == ")",
                  let id = UUID(actionIdentifier: line[line.index(after: start)...].dropLast()), seen.insert(id).inserted else {
                throw ActionError.shortcut
            }
            let name = line[..<start].trimmingCharacters(in: .whitespaces)
            guard CustomAction.validShortcutName(name) else { throw ActionError.shortcut }
            shortcuts.append(CustomAction.Shortcut(id: id, name: name))
        }
        return shortcuts
    }
}
