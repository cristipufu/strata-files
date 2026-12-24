import AppKit
import StrataSupport

extension Notification.Name {
    /// A `PlaceChecks` read found something changed; the object is the `PlaceChecks`.
    package static let placesChecked = Notification.Name("StrataPlacesChecked")
}

/// Which of the folders Strata offers (favorites, its default places, folders you visit) are there, what Finder calls
/// them, and the disks mounted, read away from the main thread. The sidebar lists them each time a window comes
/// forward, ⌘K and path suggestions each time they open: a folder on a server that stopped answering would hold the
/// app until the server timed out. Lists show what was last read, and update when a read finds a change.
@MainActor package final class PlaceChecks {
    package nonisolated struct Snapshot: Sendable, Equatable {
        package var volumes: [Place] = []
        package var folders: Set<FilePathKey> = []
        package var missing: Set<FilePathKey> = []
        package var names: [FilePathKey: String] = [:]
        private(set) var mediaSymbols = Places.mediaSymbols

        /// Both a second mount of the same share and conflicting records for one path are ambiguous.
        package func mountedVolume(for address: ShareAddress) -> Place? {
            let matches = volumes.filter { $0.remountAddress?.key == address.key }
            guard matches.count == 1, let volume = matches.first, volume.url.isFileURL else { return nil }
            let root = FilePathKey(volume.url)
            guard !root.isRoot, !volumes.contains(where: { $0.remountAddress?.key != address.key && FilePathKey($0.url) == root }) else { return nil }
            return volume
        }

        mutating func recordFolder(_ key: FilePathKey, name: String, identity: (String) -> FileIdentity?) {
            folders.insert(key)
            names[key] = name

            // On a case-sensitive disk, Pictures and pictures can be different folders.
            guard mediaSymbols[key] == nil,
                  let candidate = Places.mediaSymbols.first(where: { $0.key.spelling.caseInsensitiveCompare(key.spelling) == .orderedSame }),
                  let folder = identity(key.spelling), folder == identity(candidate.key.spelling) else { return }
            mediaSymbols[key] = candidate.value
        }
    }

    package typealias Read = ([String]) async -> Snapshot

    package private(set) var snapshot = Snapshot()
    private let preferences: Prefs
    private let visits: Frecency
    private let read: Read
    private let workspace: NotificationCenter
    package private(set) var task: Task<Void, Never>?
    private var readAgain = false

    /// `workspace`: where macOS says disks come and go (`NSWorkspace`'s own center, for the app).
    package init(preferences: Prefs, visits: Frecency, workspace: NotificationCenter, read: @escaping Read) {
        self.preferences = preferences
        self.visits = visits
        self.read = read
        self.workspace = workspace
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification,
                     NSWorkspace.didRenameVolumeNotification] {
            workspace.addObserver(self, selector: #selector(volumesChanged), name: name, object: nil)
        }
    }

    isolated deinit {
        workspace.removeObserver(self)
        task?.cancel()
    }

    @objc private func volumesChanged() { refresh() }

    /// Whether `path` was a folder when last read; nil until it's been read.
    package func isFolder(_ path: String) -> Bool? {
        let key = FilePathKey(path)
        return snapshot.folders.contains(key) ? true : snapshot.missing.contains(key) ? false : nil
    }

    /// Finder's name for a folder, as last read; its own name until then.
    package func name(_ url: URL) -> String { snapshot.names[FilePathKey(url.path)] ?? url.lastPathComponent }

    /// Visited folders, best first, at most `limit`, leaving out those a read found gone.
    package func visited(limit: Int) -> [URL] { Array(visits.ranked().filter { isFolder($0.path) != false }.prefix(limit)) }

    /// Where `github/acme`-style lookups start: the favorites, the disks (servers too when `servers`), home and the
    /// folders in `visited` used most.
    package func lookupRoots(visited: [URL], servers: Bool) -> [URL] {
        Places.favorites(preferences: preferences, checks: self).map(\.url)
            + snapshot.volumes.filter { servers || $0.symbol != "network" }.map(\.url) + [Places.home] + visited.prefix(100)
    }

    /// Reads them all again, once the read under way (if any) is done.
    package func refresh() {
        guard task == nil else {
            readAgain = true
            return
        }
        let paths = (preferences.favoritePaths ?? []) + Places.defaultCandidates.map(\.path)
            + visits.ranked().prefix(400).map(\.path)
        let read = read
        task = Task { [weak self] in
            let found = await read(paths)
            guard let self else { return }
            self.task = nil
            if found != self.snapshot {
                self.snapshot = found
                NotificationCenter.default.post(name: .placesChecked, object: self)
            }
            if self.readAgain {
                self.readAgain = false
                self.refresh()
            }
        }
    }

    @concurrent package static func read(_ paths: [String]) async -> Snapshot {
        var snapshot = Snapshot(volumes: Places.volumes())
        let shares = snapshot.volumes.filter { $0.symbol == "network" }.map(\.url)
        if !shares.isEmpty {
            let addresses = await Places.remountAddresses(shares)
            for index in snapshot.volumes.indices { snapshot.volumes[index].remountAddress = addresses[snapshot.volumes[index].url] }
        }
        for key in Set(paths.map(FilePathKey.init)) {
            let path = key.spelling
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue {
                snapshot.recordFolder(key, name: FileManager.default.displayName(atPath: path), identity: FileIdentity.read)
            } else {
                snapshot.missing.insert(key)
            }
        }
        return snapshot
    }
}
