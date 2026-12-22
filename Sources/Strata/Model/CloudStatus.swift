import Foundation
import StrataSupport

/// iCloud Drive and File Provider (Dropbox, OneDrive, Google Drive…) state of an item: in the cloud only, on its way
/// down or up, or here. Read only for items in such folders, so ordinary folders pay nothing.
package nonisolated enum CloudStatus: Sendable, Equatable {
    /// Only in the cloud (Download Now brings it here).
    case cloudOnly
    /// A File Provider placeholder. Its provider owns upload state and eviction.
    case providerOnly
    /// There is no confirmation that this item is current in both places.
    case local
    case outdated
    case syncIssue
    case downloading
    case uploading
    /// Here, not uploaded yet (its download can't be removed until it is).
    case waitingToUpload
    /// Here, and in the cloud (Remove Download frees the space).
    case downloaded
    /// The folder's own metadata says nothing about the availability of its children.
    case folder
    case partlyDownloaded

    package static let keys: Set<URLResourceKey> = [
        .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey, .ubiquitousItemIsDownloadingKey,
        .ubiquitousItemIsUploadingKey, .ubiquitousItemIsUploadedKey, .ubiquitousItemHasUnresolvedConflictsKey,
        .ubiquitousItemDownloadingErrorKey, .ubiquitousItemUploadingErrorKey,
    ]

    /// The item's state, or nil when it isn't a cloud item.
    package static func read(_ url: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser) -> CloudStatus? {
        var info = stat()
        guard CloudFolders.isLocalFile(url), lstat(url.path, &info) == 0, [S_IFREG, S_IFDIR].contains(info.st_mode & S_IFMT) else { return nil }
        // A fresh URL: resource values are cached per URL object, and these change while you watch.
        let fresh = URL(fileURLWithPath: url.path)
        guard let values = try? fresh.resourceValues(forKeys: keys) else { return nil }
        guard values.isUbiquitousItem == true else {
            guard CloudFolders.providerRoot(for: url, home: home) != nil else { return nil }
            return providerStatus(flags: info.st_flags)
        }
        let unresolved = values.ubiquitousItemHasUnresolvedConflicts == true || values.ubiquitousItemDownloadingError != nil
            || values.ubiquitousItemUploadingError != nil
        return ubiquitousStatus(downloading: values.ubiquitousItemIsDownloading, uploading: values.ubiquitousItemIsUploading,
                                downloadStatus: values.ubiquitousItemDownloadingStatus, uploaded: values.ubiquitousItemIsUploaded,
                                isDirectory: info.st_mode & S_IFMT == S_IFDIR, dataless: DatalessFile.isDataless(info), unresolved: unresolved)
    }

    package static func ubiquitousStatus(downloading: Bool?, uploading: Bool?, downloadStatus: URLUbiquitousItemDownloadingStatus?,
                                         uploaded: Bool?, isDirectory: Bool = false, dataless: Bool = false, unresolved: Bool = false) -> CloudStatus {
        if downloading == true { return .downloading }
        if uploading == true { return .uploading }
        if dataless || downloadStatus == .notDownloaded { return .cloudOnly }
        if unresolved { return .syncIssue }
        if uploaded == false { return .waitingToUpload }
        // Foundation's .downloaded means a newer version is available.
        if downloadStatus == .downloaded { return .outdated }
        guard uploaded == true, downloadStatus == .current else { return .local }
        return isDirectory ? .folder : .downloaded
    }

    package static func providerStatus(flags: UInt32) -> CloudStatus {
        flags & UInt32(SF_DATALESS) != 0 ? .providerOnly : .local
    }

    /// Whether `folder` holds cloud items: iCloud Drive, a File Provider folder (`~/Library/CloudStorage`), or anything
    /// the system reports as ubiquitous.
    package static func isCloudFolder(_ folder: URL) -> Bool {
        let path = folder.lexicallyStandardized.path
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if CloudFolders.contains(folder, in: URL(fileURLWithPath: home + "/Library/Mobile Documents"))
            || CloudFolders.contains(folder, in: URL(fileURLWithPath: home + "/Library/CloudStorage")) { return true }
        return (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.isUbiquitousItemKey]))?.isUbiquitousItem == true
    }

    /// Whether it's mid-transfer (worth checking again soon).
    package var isActive: Bool { self == .downloading || self == .uploading || self == .waitingToUpload }
    package var isPlaceholder: Bool { self == .cloudOnly || self == .providerOnly }
    package var isPendingDownload: Bool { isPlaceholder || self == .downloading }
    package var isRemovable: Bool { self == .downloaded }
    package var canDownload: Bool {
        switch self {
        case .cloudOnly, .providerOnly, .outdated, .folder, .partlyDownloaded: true
        default: false
        }
    }
}
