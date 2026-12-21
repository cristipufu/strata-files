import Foundation

/// Both sidebar modes use the same snapshot. Match by remount address only. A disk with the
/// same name (or a new occupant of the old mount point) must keep its own row and actions.
struct ShareLocations {
    let shares: [SavedShare]
    private let mounts: [UUID: Place]
    private let profiles: [FilePathKey: SavedShare]

    init(shares: [SavedShare], snapshot: PlaceChecks.Snapshot) {
        self.shares = shares
        var mounted: [UUID: Place] = [:]
        var assigned: [FilePathKey: SavedShare] = [:]
        for share in shares {
            guard let volume = snapshot.mountedVolume(for: share.address) else { continue }
            mounted[share.id] = volume
            assigned[volume.url.fileViewKey] = share
        }
        mounts = mounted
        profiles = assigned
    }

    func volume(for share: SavedShare) -> Place? { mounts[share.id] }
    func share(on volume: Place) -> SavedShare? { profiles[volume.url.fileViewKey] }
}

/// A menu, button or pending drop can outlive its row. Children inherit the original
/// mount so that reusing its path cannot redirect an action to a different share.
struct SidebarFolder {
    let url: URL
    private let mount: (share: SavedShare, root: FilePathKey)?

    init(_ url: URL, share: SavedShare? = nil, parent: SidebarFolder? = nil) {
        self.url = url
        mount = share.map { ($0, url.fileViewKey) } ?? parent?.mount
    }

    func current(in places: PlaceChecks, shares: NetworkShareStore) -> URL? {
        guard url.isFileURL else { return nil }
        guard let mount else { return url }
        guard shares.all.contains(mount.share),
              places.snapshot.mountedVolume(for: mount.share.address)?.url.fileViewKey == mount.root else { return nil }
        return url
    }
}
