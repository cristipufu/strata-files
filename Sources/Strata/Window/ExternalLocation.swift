import Foundation
import StrataArchives
import Synchronization
import UniformTypeIdentifiers

nonisolated struct ExternalLocation: Sendable, Equatable {
    enum Action: Sendable, Equatable {
        case open, reveal, showFolder
        // AppKit can deliver file URLs and strata://open links together. Only the former open archive contents.
        case openDocuments(at: IndexSet)

        var checksKind: Bool {
            switch self {
            case .open, .openDocuments: true
            case .reveal, .showFolder: false
            }
        }
    }

    let folder: URL
    private(set) var selection: [URL] = []
    let archive: URL?

    init(folder: URL) {
        self.folder = folder.lexicallyStandardized
        archive = nil
    }

    private init(archive: URL) {
        self.archive = archive
        folder = archive.deletingLastPathComponent().lexicallyStandardized
        selection = [archive]
    }

    typealias Reader = @Sendable ([URL], Action) async throws -> [ExternalLocation]

    @concurrent static func read(_ urls: [URL], action: Action) async throws -> [ExternalLocation] {
        try await read(urls, action: action, requiring: nil)
    }

    /// A caller expecting a reply can require every path to pass its checks before any pane changes.
    @concurrent static func read(_ urls: [URL], action: Action,
                                 requiring check: (@Sendable (URL) -> Bool)?) async throws -> [ExternalLocation] {
        let paths = await ExternalPath.read(urls, action: action, within: .seconds(2), requiring: check)
        try Task.checkCancellation()
        guard paths.count == urls.count else { throw CocoaError(.fileReadUnknown) }
        if check != nil, paths.contains(where: { $0.opening == .missing }) { throw CocoaError(.fileNoSuchFile) }
        return grouped(paths)
    }

    /// The order comes from the caller. A folder and files opened inside it share one view.
    static func grouped(_ paths: [ExternalPath]) -> [ExternalLocation] {
        var locations: [ExternalLocation] = []
        var indices: [String: Int] = [:]
        var selected = Set<String>()
        var archives = Set<String>()
        for path in paths {
            if path.opensArchive {
                if archives.insert(PathSpelling.short(path.url)).inserted {
                    locations.append(ExternalLocation(archive: path.url))
                }
                continue
            }
            let item = path.opening != .folder && path.url.path != "/"
            let folder = item ? path.url.deletingLastPathComponent() : path.url
            let key = PathSpelling.short(folder)
            let index = indices[key] ?? locations.count
            if index == locations.count {
                indices[key] = index
                locations.append(ExternalLocation(folder: folder))
            }
            if item, selected.insert(PathSpelling.short(path.url)).inserted {
                locations[index].selection.append(path.url)
            }
        }
        return locations
    }
}

nonisolated struct ExternalPath: Sendable {
    let url: URL
    let opening: FileEntry.Opening
    private(set) var opensArchive = false

    /// A reveal needs only the supplied spelling. A typed ".." has to follow the links on its way.
    /// Each disk gets its own worker, so one sleeping share can only hold up its own paths.
    @concurrent static func read(_ urls: [URL], action: ExternalLocation.Action, within patience: Duration,
                                 requiring check: (@Sendable (URL) -> Bool)? = nil,
                                 reader: @escaping @Sendable (URL) -> FileEntry.Opening = FileEntry.readOpening,
                                 disk: @escaping @Sendable (String) -> String = DiskOfPath.of) async -> [ExternalPath] {
        let needsRead = urls.indices.filter { check != nil || action.checksKind || urls[$0].pathComponents.contains("..") }
        guard !needsRead.isEmpty else { return urls.map { known($0, action: action) } }
        let byDisk = Dictionary(grouping: needsRead) { disk(urls[$0].path) }
        let answered = await readDisks(byDisk, within: patience) { index in
            let url = urls[index]
            let location = url.pathComponents.contains("..") ? TypedPath.location(of: url) : url
            if let check, !check(location) { return ExternalPath(url: location, opening: .missing) }
            guard action.checksKind else { return known(location, action: action) }
            var path = ExternalPath(url: location, opening: reader(location))
            if case .openDocuments(let documents) = action, documents.contains(index), path.opening == .item {
                path.opensArchive = isArchiveDocument(location)
            }
            return path
        }
        var paths: [ExternalPath] = []
        for (index, url) in urls.enumerated() {
            if Task.isCancelled { return [] }
            if let found = answered[index] {
                paths.append(found)
            } else if check != nil || url.pathComponents.contains("..") {
                // A required check or a link followed by ".." can't safely be guessed.
                return []
            } else if !action.checksKind {
                paths.append(known(url, action: action))
            } else {
                paths.append(ExternalPath(url: url, opening: await opening(spelled: url)))
            }
        }
        return paths
    }

    private static func isArchiveDocument(_ url: URL) -> Bool {
        guard ArchiveKind.isArchiveDocument(url.lastPathComponent),
              let values = try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey, .isAliasFileKey]) else {
            return false
        }
        return values.isRegularFile == true && values.isAliasFile != true
    }

    /// Keep each answer as it arrives. Cancellation releases the caller even if a disk never answers.
    private static func readDisks(_ byDisk: [String: [Int]], within patience: Duration,
                                  read: @escaping @Sendable (Int) -> ExternalPath) async -> [Int: ExternalPath] {
        let answers = Mutex<[Int: ExternalPath]>([:])
        await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                try? await Task.sleep(for: patience)
                return false
            }
            for indices in byDisk.values {
                group.addTask { @Sendable in
                    await OwnThread.runUnlessCancelled { cancelled in
                        for index in indices {
                            if cancelled() { break }
                            let path = read(index)
                            answers.withLock { $0[index] = path }
                        }
                        return true
                    } ?? false
                }
            }
            for _ in byDisk.indices {
                guard await group.next() == true else { break }
            }
            group.cancelAll()
        }
        return answers.withLock { $0 }
    }

    private static func known(_ url: URL, action: ExternalLocation.Action) -> ExternalPath {
        ExternalPath(url: url, opening: action == .showFolder ? .folder : .item)
    }

    /// A disk that hasn't answered in time goes by the system's URL spelling. Packages also end in a slash.
    @concurrent static func opening(spelled url: URL) async -> FileEntry.Opening {
        guard url.hasDirectoryPath else { return .item }
        let isPackage = !url.pathExtension.isEmpty
            && UTType(filenameExtension: url.pathExtension, conformingTo: .directory)?.conforms(to: .package) == true
        return isPackage ? .item : .folder
    }
}
