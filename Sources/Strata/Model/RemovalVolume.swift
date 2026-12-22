import Foundation

nonisolated package enum RemovalVolume: Sendable, Equatable {
    case writable, localMacFUSE(URL), readOnly, protectedSystem

    package typealias Reader = @Sendable (URL) -> RemovalVolume

    package static func read(_ item: URL) -> Self {
        var volume = statfs()
        // Removing a link changes its parent, never the volume its target belongs to.
        guard statfs(item.deletingLastPathComponent().path, &volume) == 0 else { return .writable }
        if volume.f_flags & UInt32(MNT_RDONLY) != 0 {
            return volume.f_flags & UInt32(MNT_ROOTFS) != 0 ? .protectedSystem : .readOnly
        }
        guard volume.f_flags & UInt32(MNT_LOCAL) != 0,
              withUnsafeBytes(of: volume.f_fstypename, { $0.prefix { $0 != 0 }.elementsEqual("macfuse".utf8) })
        else { return .writable }
        let path = withUnsafeBytes(of: volume.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return .localMacFUSE(URL(filePath: path, directoryHint: .isDirectory))
    }

    package static func refusal(in items: [URL], read: Reader, macFUSE: (URL, URL) -> Void = { _, _ in }) -> Refusal? {
        for item in items {
            let volume = read(item)
            switch volume {
            case .writable: break
            case .localMacFUSE(let root): macFUSE(item, root)
            case .readOnly, .protectedSystem: return Refusal(item: item, volume: volume)
            }
        }
        return nil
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
