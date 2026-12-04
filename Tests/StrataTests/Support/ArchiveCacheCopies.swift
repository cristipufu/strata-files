import Foundation
@testable import Strata
@testable import StrataFiles
@testable import StrataModel

/// Copies of archives in Strata's cache, made by hand: what opening an archive as a folder leaves there.
enum ArchiveCacheCopies {
    /// A finished copy in the cache (`<entry>/contents`), holding a link out to `outside`, last opened `days` ago.
    static func copy(of archive: URL?, linkingTo outside: URL, usedDaysAgo days: Double = 0) throws -> URL {
        let fm = FileManager.default
        let entry = ArchiveCache.root.appending(path: "test-\(UUID().uuidString)", directoryHint: .isDirectory)
        let top = entry.appending(path: "contents", directoryHint: .isDirectory)
        try fm.createDirectory(at: top, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: top.appending(path: "out"), withDestinationURL: outside)
        if let archive { try ArchiveCache.finish(top, from: archive) }
        try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -days * 86400)], ofItemAtPath: entry.path)
        return entry
    }
}
