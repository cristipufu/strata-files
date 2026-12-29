import CryptoKit
import Foundation
import StrataFiles
import StrataSupport
import Synchronization

nonisolated enum FileChecksum: String, CaseIterable, Sendable {
    case sha256 = "SHA-256", sha1 = "SHA-1", md5 = "MD5"

    static func expected(_ input: String) -> (algorithm: Self, hex: String)? {
        guard input.utf8.prefix(1025).count <= 1024 else { return nil }
        var hex = ""
        for character in input where !character.isWhitespace {
            guard character.isASCII, character.isHexDigit, hex.utf8.count < 64 else { return nil }
            hex.append(character)
        }
        let algorithm: Self
        switch hex.utf8.count {
        case 64: algorithm = .sha256
        case 40: algorithm = .sha1
        case 32: algorithm = .md5
        default: return nil
        }
        return (algorithm, hex.lowercased())
    }

    @MainActor static func supports(_ entry: FileEntry, in services: BrowserServices) -> Bool {
        entry.isListed && entry.isRegular && !entry.isAlias && !entry.isSymlink
            && !ReadOnlyCopies.containsListedItem(entry, copies: services.copies)
            && !services.cloud.awaitsDownload(entry.locationKey)
    }

    func calculate(_ entries: [FileEntry], cancelled: () -> Bool, progress: (Double) -> Void,
                   read: FileRead.Reader = { try FileRead.chunk($0, upToCount: $1) }) throws -> String {
        guard !entries.isEmpty else { throw POSIXError(.EINVAL) }
        return try DatalessFile.withoutMaterializing {
            guard DatalessFile.materializesNothing else { throw POSIXError(.EDEADLK) }
            let sameFolder = entries.allSatisfy { $0.url.deletingLastPathComponent() == entries[0].url.deletingLastPathComponent() }
            var lines: [String] = []
            var stamps: [FileReadSource.Stamp] = []
            for (index, entry) in entries.enumerated() {
                if cancelled() { throw CancellationError() }
                let source = try FileReadSource(entry.url, resolveParent: false)
                guard entry.matchesForReading(source.chosen.identity),
                      entry.size == nil || entry.size == source.size else { throw POSIXError(.ESTALE) }
                let file = try source.open()
                defer { try? file.close() }
                func digest<H: HashFunction>(_ hash: H) throws -> String {
                    var hash = hash
                    var count: Int64 = 0
                    while count < source.size {
                        if cancelled() { throw CancellationError() }
                        let limit = Int(min(1024 * 1024, source.size - count))
                        guard let data = try read(file, limit), !data.isEmpty, data.count <= limit else { throw POSIXError(.EIO) }
                        hash.update(data: data)
                        count += Int64(data.count)
                        progress((Double(index) + Double(count) / Double(source.size)) / Double(entries.count))
                    }
                    return hash.finalize().map { String(format: "%02x", $0) }.joined()
                }
                let hex: String
                switch self {
                case .sha256: hex = try digest(SHA256())
                case .sha1: hex = try digest(Insecure.SHA1())
                case .md5: hex = try digest(Insecure.MD5())
                }
                if cancelled() { throw CancellationError() }
                try source.verify(file)
                if entries.count == 1 { return hex }
                stamps.append(source.stamp)
                let path = sameFolder ? entry.url.lastPathComponent : entry.url.path
                // shasum reads standard input for a bare dash.
                let name = path == "-" ? "./-" : path
                // shasum prefixes escaped lines with a backslash. A name must never create another record.
                let escaped = name.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\n", with: "\\n")
                lines.append((escaped == name ? "" : "\\") + hex + "  " + escaped)
            }
            // An earlier file can change while a later one is read. Keep stamps, never a descriptor per selection.
            for (entry, stamp) in zip(entries, stamps) {
                if cancelled() { throw CancellationError() }
                guard try FileReadSource(entry.url, resolveParent: false).stamp == stamp else { throw POSIXError(.ESTALE) }
            }
            return lines.joined(separator: "\n")
        }
    }
}

@MainActor final class ChecksumRequest {
    private(set) var task: Task<Void, Never>?
    private var updates: LatestUpdate<Double>?
    private let reads = WorkAllowance(limit: 1)

    isolated deinit { cancel() }

    func cancel() {
        updates?.cancel()
        updates = nil
        task?.cancel()
        task = nil
    }

    func start(_ entries: [FileEntry], algorithm: FileChecksum, progress: @escaping @MainActor (Double) -> Void,
               completion: @escaping @MainActor (Result<String, Error>) -> Void) {
        cancel()
        let updates = LatestUpdate<Double>(apply: progress)
        self.updates = updates
        task = Task { [weak self, reads] in
            // Keep the slot until a blocked read returns, even if its result was cancelled.
            let result = await reads.run { () -> Result<String, Error> in
                let cancelled = Mutex(false)
                return await withTaskCancellationHandler {
                    await OwnThread.run {
                        Result { try algorithm.calculate(entries, cancelled: { cancelled.withLock { $0 } }, progress: updates.send) }
                    }
                } onCancel: { cancelled.withLock { $0 = true } }
            }
            updates.cancel()
            guard let self, !Task.isCancelled, let result else { return }
            self.updates = nil
            self.task = nil
            completion(result)
        }
    }
}
