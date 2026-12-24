import Foundation

nonisolated package enum RemovalVolume: Sendable, Equatable {
    case writable, mounted(URL), readOnly, protectedSystem

    package typealias Reader = @Sendable (URL) -> RemovalVolume

    package static func read(_ item: URL) -> Self {
        var volume = statfs()
        // Removing a link changes its parent, never the volume its target belongs to.
        guard statfs(item.deletingLastPathComponent().path, &volume) == 0 else { return .writable }
        if volume.f_flags & UInt32(MNT_RDONLY) != 0 {
            return volume.f_flags & UInt32(MNT_ROOTFS) != 0 ? .protectedSystem : .readOnly
        }
        let path = withUnsafeBytes(of: volume.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        // The startup disk uses the home Trash. Other mounts, including shares, may have a per-user Trash.
        guard path != "/", path != "/System/Volumes/Data", path.hasPrefix("/") else { return .writable }
        return .mounted(URL(filePath: path, directoryHint: .isDirectory))
    }

    package static func refusal(in items: [URL], read: Reader) -> Refusal? {
        for item in items {
            if let refusal = read(item).refusal(for: item) { return refusal }
        }
        return nil
    }

    package func refusal(for item: URL) -> Refusal? {
        switch self {
        case .writable, .mounted: nil
        case .readOnly, .protectedSystem: Refusal(item: item, volume: self)
        }
    }

    package struct Refusal: LocalizedError {
        package let item: URL
        package let volume: RemovalVolume

        package var errorDescription: String? {
            volume == .protectedSystem
                ? String(localized: "“\(item.lastPathComponent)” is protected by macOS.", comment: "File removal refused on the read-only system volume")
                : String(localized: "“\(item.lastPathComponent)” is on a read-only disk.", comment: "File removal refused on a read-only volume")
        }

        package var recoverySuggestion: String? {
            volume == .protectedSystem
                ? String(localized: "macOS does not allow this system item to be moved to Trash or deleted.")
                : String(localized: "Files on this disk can’t be moved to Trash or deleted while the disk is read-only.")
        }
    }
}
