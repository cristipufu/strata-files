import Foundation
import StrataFiles
import StrataModel
import UniformTypeIdentifiers

@MainActor final class InspectorMediaDetails {
    private struct Key: Equatable {
        let url: URL
        let number: UInt64?
        let modified: Date?
        let size: Int64?
    }

    private let copies: CopyProviders
    private let cloud: CloudStore
    private let read: MediaDetails.Reader
    private var key: Key?
    private var revision = 0
    private(set) var task: Task<Void, Never>?
    private(set) var value: MediaDetails?
    var url: URL? { key?.url }
    var onChange: (() -> Void)?

    init(copies: CopyProviders, cloud: CloudStore, read: @escaping MediaDetails.Reader) {
        self.copies = copies
        self.cloud = cloud
        self.read = read
    }

    isolated deinit { task?.cancel() }

    private static let supportedExtensions: Set<String> = [
        "xlsx", "ods", "epub", "cbz", "sqlite", "sqlite3", "db", "parquet",
        "ttf", "otf", "ttc", "woff", "sketch", "procreate", "kra", "ora",
        "gpx", "kml", "geojson", "cer", "crt", "der", "pem",
        "mobileprovision", "provisionprofile", "safetensors", "gguf", "npy",
    ]

    static func canInspect(_ entry: FileEntry) -> Bool {
        let ext = entry.url.pathExtension.lowercased()
        if ext == "app", entry.isDirectory { return true }
        guard entry.isRegular else { return false }
        if supportedExtensions.contains(ext) { return true }
        return entry.contentType.map {
            $0.conforms(to: .image) || $0.conforms(to: .audiovisualContent) || $0.conforms(to: .font)
        } == true
    }

    func show(_ entry: FileEntry?) {
        guard let entry, Self.canInspect(entry), !entry.isSymlink,
              !cloud.awaitsDownload(entry.locationKey), !copies.isPlaceholder(entry.url) else {
            cancel()
            return
        }
        let key = Key(url: entry.url, number: entry.fileNumber, modified: entry.modified, size: entry.size)
        guard self.key != key else { return }
        let previous = task
        revision += 1
        value = nil
        self.key = key
        let read = read, revision = revision, copies = copies, cloud = cloud
        task = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let value = cloud.awaitsDownload(entry.locationKey) || copies.isPlaceholder(entry.url)
                ? nil : await read(entry.url, entry.contentType)
            guard !Task.isCancelled, let self, self.revision == revision else { return }
            task = nil
            guard let value, !cloud.awaitsDownload(entry.locationKey), !copies.isPlaceholder(entry.url) else {
                self.key = nil
                self.value = nil
                return
            }
            self.value = value
            onChange?()
        }
        previous?.cancel()
    }

    func cancel() {
        revision += 1
        let previous = task
        task = nil
        key = nil
        value = nil
        previous?.cancel()
    }
}
