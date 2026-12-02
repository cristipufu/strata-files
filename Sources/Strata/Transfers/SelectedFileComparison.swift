import Foundation
import StrataModel
import StrataSupport

/// Compares the exact bytes first. A bounded text diff is an additional explanation of a difference.
package nonisolated enum SelectedFileComparison {
    package enum Outcome: Sendable {
        case identical, different, text(LineDiff.Result)
    }

    private static let chunkSize = 128 * 1024
    private static let maxTextBytes = 1_000_000

    package static func compare(left: URL, right: URL) async throws -> Outcome {
        let stopped = StopFlag()
        let result = await withTaskCancellationHandler {
            await OwnThread.runUnlessCancelled {
                Result {
                    try DatalessFile.withoutMaterializing {
                        try compare(FileReadSource(left), FileReadSource(right), stopped: stopped)
                    }
                }
            }
        } onCancel: { stopped.set() }
        guard let result else { throw CancellationError() }
        return try result.get()
    }

    private static func compare(_ left: FileReadSource, _ right: FileReadSource, stopped: StopFlag) throws -> Outcome {
        guard left.chosen.identity != right.chosen.identity else { throw POSIXError(.EINVAL) }
        let a = try left.open()
        defer { try? a.close() }
        let b = try right.open()
        defer { try? b.close() }
        let outcome: Outcome
        if max(left.size, right.size) <= maxTextBytes {
            let old = try read(a, count: Int(left.size), stopped: stopped)
            let new = try read(b, count: Int(right.size), stopped: stopped)
            if old == new {
                outcome = .identical
            } else if let x = text(old), let y = text(new), let diff = LineDiff.compute(old: x, new: y), !diff.isIdentical {
                outcome = .text(diff)
            } else {
                outcome = .different
            }
        } else {
            var remaining = left.size
            var equal = left.size == right.size
            while equal && remaining > 0 {
                let count = Int(min(remaining, Int64(chunkSize)))
                equal = try read(a, count: count, stopped: stopped) == read(b, count: count, stopped: stopped)
                remaining -= Int64(count)
            }
            outcome = equal ? .identical : .different
        }
        try left.verify(a)
        try right.verify(b)
        if stopped.isSet { throw CancellationError() }
        return outcome
    }

    private static func read(_ file: FileHandle, count: Int, stopped: StopFlag) throws -> Data {
        var data = Data()
        data.reserveCapacity(count)
        while data.count < count {
            if stopped.isSet { throw CancellationError() }
            let request = min(chunkSize, count - data.count)
            guard let part = try FileRead.chunk(file, upToCount: request), !part.isEmpty, part.count <= request
            else { throw CocoaError(.fileReadCorruptFile) }
            data.append(part)
        }
        return data
    }

    private static func text(_ data: Data) -> String? {
        guard !data.contains(where: { $0 < 9 || ($0 > 13 && $0 < 32) }) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
