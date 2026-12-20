import Foundation
import StrataArchives
import StrataSupport

/// The space left in your iCloud account, shared by every pane that shows a folder in iCloud. The first answer can take
/// seconds, so panes wait for one read together and reuse it for a minute.
@MainActor final class ICloudStorage {
    static let freshness: TimeInterval = 60
    private let read: @Sendable () async -> Int64?
    private let now: @Sendable () -> Date
    private var sampledAt: Date?
    private var reading: Task<Int64?, Never>?
    private(set) var free: Int64?

    init(read: @escaping @Sendable () async -> Int64?, now: @escaping @Sendable () -> Date) {
        self.read = read
        self.now = now
    }

    var isFresh: Bool {
        guard let sampledAt else { return false }
        return (0..<Self.freshness).contains(now().timeIntervalSince(sampledAt))
    }

    func refresh() async {
        guard !isFresh else { return }
        if let reading {
            _ = await reading.value
            return
        }
        // Not the caller's own task: another pane may still want the answer after this one has moved on.
        let reading = Task { [weak self, read] in
            let free = await read()
            self?.finish(free)
            return free
        }
        self.reading = reading
        _ = await reading.value
    }

    private func finish(_ free: Int64?) {
        self.free = free
        sampledAt = now()
        reading = nil
    }
}

nonisolated enum ICloudReader {
    private static let executable = "/usr/bin/brctl"
    private static let timeout: TimeInterval = 30

    /// Also true for Desktop and Documents when iCloud keeps them, which no path tells.
    static func contains(_ folder: URL) async -> Bool {
        await OwnThread.runUnlessCancelled {
            (try? URL(fileURLWithPath: folder.path).resourceValues(forKeys: [.isUbiquitousItemKey]))?.isUbiquitousItem == true
        } ?? false
    }

    /// macOS has no public call for this; its own iCloud tool reports what Finder shows.
    @concurrent static func readFree() async -> Int64? {
        guard let result = try? await ProcessRunner.run(executable, ["quota"], timeout: timeout, options: .init(outputLimit: 4096)),
              result.status == 0, !result.terminatedBySignal, !result.timedOut, !result.failed else { return nil }
        return free(in: String(decoding: result.output, as: UTF8.self))
    }

    static func free(in output: String) -> Int64? {
        for line in output.split(whereSeparator: \.isNewline) {
            guard let end = line.range(of: " bytes of quota remaining")?.lowerBound,
                  let bytes = Int64(line[..<end]), bytes >= 0 else { continue }
            return bytes
        }
        return nil
    }
}
