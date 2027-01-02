import CryptoKit
import Darwin
import Foundation
import IndexBenchMetrics
import StrataIndex
import StrataModel
import StrataSupport
import Synchronization

nonisolated struct Workload: Decodable, Sendable {
    enum Phase: String, Decodable { case build, reopen, churn, verify, refresh, repair }
    enum Mode: String, Decodable { case full, compact }
    enum Events: String, Decodable { case folders, files }

    let directory: String
    let key: Data
    let phase: Phase
    let mode: Mode
    let events: Events
    let projects: Int
    let folders: Int
    let files: Int
    let sources: Int
    let uniqueSources: Bool
    let rounds: Int

    static let generated = ["node_modules", ".cache", "target"]
    var revision: Int { phase == .build || phase == .reopen ? 0 : rounds }
    var root: String { directory + "/files" }
    var changedFolders: Int { projects * Self.generated.count }
    var scopedFiles: Int { changedFolders * folders * files }
    var folderCount: Int { 1 + projects + changedFolders * (1 + folders) }
    var sourceCount: Int { projects * (sources + 1) }

    func sourceName(_ index: Int, in project: Int) -> String {
        let name = "source-\(index).swift"
        return uniqueSources ? "\(project)-" + name : name
    }

    func configuration() throws -> IndexConfig {
        let base = URL(filePath: directory, directoryHint: .isDirectory)
        let parent = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        let state = base.appending(path: "state", directoryHint: .isDirectory)
        guard base.deletingLastPathComponent().resolvingSymlinksInPath().path == parent.path,
              base.lastPathComponent.hasPrefix("strata-index-memory-"),
              PathSpelling.system(base.resolvingSymlinksInPath().path) == directory,
              Self.isPrivateDirectory(directory), Self.isPrivateDirectory(state.path), Self.isPrivateDirectory(root),
              key.count == 32, (1...256).contains(projects), (1...512).contains(folders),
              (1...8192).contains(files), (1...8192).contains(sources), (1...100).contains(rounds),
              scopedFiles + folderCount + sourceCount + changedFolders * files * rounds <= 40_000_000 else {
            throw BenchError("Invalid memory benchmark fixture or workload")
        }
        let storage = SecureStorage.Context(directory: state, caches: state, key: SymmetricKey(data: key))
        return IndexConfig(roots: [root], excluded: [], noise: [], file: storage.url(IndexPersistence.cacheName), storage: storage)
    }

    private static func isPrivateDirectory(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
            && info.st_uid == geteuid() && info.st_mode & 0o777 == 0o700
    }

    /// A compact, unique slot for each possible directory. This lets a run detect
    /// a skipped folder paired with a duplicate read without storing every path.
    struct Directory {
        enum Contents { case projects, sources(Int), folders, outputs }
        let slot: Int
        let contents: Contents
        var changes = false
    }

    func directory(at path: String) -> Directory? {
        if path == root { return Directory(slot: 0, contents: .projects) }
        guard path.hasPrefix(root + "/") else { return nil }
        let parts = path.dropFirst(root.count + 1).split(separator: "/")
        guard let project = parts.first, project.hasPrefix("project-"),
              let number = Int(project.dropFirst("project-".count)), (0..<projects).contains(number) else { return nil }
        let groupSize = 1 + folders
        let projectID = 1 + number * (1 + Self.generated.count * groupSize)
        if parts.count == 1 { return Directory(slot: projectID, contents: .sources(number)) }
        guard let group = Self.generated.firstIndex(of: String(parts[1])) else { return nil }
        let groupID = projectID + 1 + group * groupSize
        if parts.count == 2 { return Directory(slot: groupID, contents: .folders) }
        guard parts.count == 3, parts[2].hasPrefix("unit-"),
              let unit = Int(parts[2].dropFirst("unit-".count)), (0..<folders).contains(unit) else { return nil }
        return Directory(slot: groupID + 1 + unit, contents: .outputs, changes: unit == 0)
    }

    var changedPaths: [String] {
        (0..<projects).flatMap { project in
            Self.generated.map { root + "/project-\(project)/\($0)/unit-0" }
        }
    }
}

/// Each listing exists only for the lifetime of a read. No tree of simulated files lives beside the measured index.
nonisolated final class GeneratedTree: Sendable {
    private struct State {
        var revision = 0
        var listings = 0
        var tick: UInt64 = 1_000_000_000
        var lastRead: [UInt8]
        var unexpectedRead: String?
    }

    let workload: Workload
    private let state: Mutex<State>

    init(_ workload: Workload) {
        self.workload = workload
        state = Mutex(State(lastRead: Array(repeating: .max, count: workload.folderCount)))
        if workload.phase != .churn { replaceOutputs(workload.revision) }
    }

    var listings: Int { state.withLock { $0.listings } }
    var tick: UInt64 { state.withLock { $0.tick } }

    func replaceOutputs(_ revision: Int) { state.withLock { $0.revision = revision } }
    func settle() { state.withLock { $0.tick += IndexQuietWait.nanoseconds(IndexWaitingTrees.maximumDelay) } }

    func finishMeasurement() throws {
        if let path = state.withLock({ state in
            state.lastRead.removeAll()
            return state.unexpectedRead
        }) { throw BenchError("Duplicate or unexpected directory read at \(path)") }
    }

    private func recordRead(_ folder: Workload.Directory?, at path: String) -> Int {
        state.withLock { state in
            state.listings += 1
            guard !state.lastRead.isEmpty else { return state.revision }
            let revision = UInt8(clamping: state.revision)
            guard let folder, (workload.phase != .churn || folder.changes),
                  state.lastRead[folder.slot] != revision else {
                state.unexpectedRead = path
                return state.revision
            }
            state.lastRead[folder.slot] = revision
            return state.revision
        }
    }

    func read(_ path: String, items: inout [ScannedItem], names: inout [UInt8],
              buffer: UnsafeMutableRawBufferPointer, stop: () -> Bool) -> Int32 {
        let directory = workload.directory(at: path)
        let revision = recordRead(directory, at: path)
        guard !stop() else { return ECANCELED }
        guard let directory else { return ENOENT }
        func add(_ name: String, directory: Bool = false, size: Int64 = 0) {
            items.append(ScannedItem(nameOffset: names.count, nameLength: name.utf8.count, isDirectory: directory,
                                     isPackage: false, isSymlink: false, isHidden: name.hasPrefix("."), isMountPoint: false,
                                     size: size, mtime: 1, allocatedSize: directory ? 0 : 4096))
            names.append(contentsOf: name.utf8)
        }
        switch directory.contents {
        case .projects:
            for project in 0..<workload.projects { add("project-\(project)", directory: true) }
        case .sources(let project):
            add("Cargo.toml", size: 31)
            for i in 0..<workload.sources { add(workload.sourceName(i, in: project), size: 23) }
            for name in Workload.generated { add(name, directory: true) }
        case .folders:
            for i in 0..<workload.folders { add("unit-\(i)", directory: true) }
        case .outputs:
            let version = directory.changes ? revision : 0
            for i in 0..<workload.files {
                if i.isMultiple(of: 256), stop() { return ECANCELED }
                add("artifact-\(version)-\(i).bin", size: Int64(100 + version))
            }
        }
        return 0
    }
}
