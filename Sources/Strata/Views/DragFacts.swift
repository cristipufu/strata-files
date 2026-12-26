import AppKit

/// What drop checks ask the disk while a drag moves (where items really are, which disk, whether a folder opens or is
/// a package), read away from the main thread once per drag: views ask on every move of the pointer, and on a server
/// each answer is a round trip. Until a fact is read, the checks go by what the paths say; the drop itself waits for
/// what it asks (`FileDrop.decided`).
final class DragFacts {
    nonisolated struct Fact: Sendable {
        let realPath: String
        let identity: FileIdentity?
        let opens: Bool
        let isPackage: Bool
        /// A folder itself, not a link to one.
        let isFolder: Bool
        let isVolume: Bool
        let canChangeContents: Bool
    }

    private static var active: [Int: DragFacts] = [:]
    private weak var drag: NSDraggingInfo?

    /// AppKit identifies one drag across callbacks by its sequence. Another drag can
    /// start before the first is accepted. Keep neither its source nor its pasteboard alive.
    static func of(_ info: NSDraggingInfo) -> DragFacts {
        let sequence = info.draggingSequenceNumber
        if let facts = active[sequence] {
            facts.drag = info
            return facts
        }
        active = active.filter { $0.value.drag != nil && $0.value.drag !== info }
        let facts = DragFacts(sequence: sequence, read: DragFacts.read)
        facts.drag = info
        active[facts.sequence] = facts
        return facts
    }

    /// Leaving a view can lead into another one. Only the end of the drag releases
    /// the cache. An accepted drop still holds its own reads until its decision.
    static func end(_ info: NSDraggingInfo) {
        active[info.draggingSequenceNumber] = nil
    }

    private var displayed: FileDragOffer?

    /// The keys can go up before a busy main thread takes the drop. Keep what the
    /// pointer last showed while the button was down, even for a final validation.
    func offer(for info: NSDraggingInfo) -> FileDragOffer {
        let held = (info as? DragKeys)?.isButtonDown ?? (NSEvent.pressedMouseButtons & 1 != 0)
        if !held, let displayed { return displayed }
        let offer = FileDragOffer(info)
        displayed = offer
        return offer
    }

    private let sequence: Int
    private var facts: [String: Fact] = [:]
    private let reader: @Sendable ([String]) -> [String: Fact]
    private lazy var reads = BatchedReads(read: reader) { [weak self] found in
        self?.facts.merge(found) { _, new in new }
    }
    /// Asked about and not yet known, since `answer` began.
    private var unknown: Set<String> = []

    init(sequence: Int, read: @escaping @Sendable ([String]) -> [String: Fact]) {
        self.sequence = sequence
        reader = read
    }

    /// What's known of `path`; nil until it's been read (it's asked for).
    private func fact(_ path: String) -> Fact? {
        if let fact = facts[path] { return fact }
        unknown.insert(path)
        reads.request(path)
        return nil
    }

    func settled() async {
        await reads.settled()
    }

    /// `body`'s answer from what's known, and the paths it asked about that aren't (they're being read).
    func answer<T>(_ body: (DragFacts) -> T) -> (value: T, unknown: Set<String>) {
        unknown = []
        let value = body(self)
        return (value, unknown)
    }

    /// Returns once `paths` have been read; the drag's other reads may still be going.
    func read(_ paths: Set<String>) async {
        await reads.settled(paths)
    }

    enum Destination { case insideSelection, currentFolder, other }

    /// Resolve folders on both sides, keeping the final component of a dragged link intact.
    /// Ask about every parent even if an earlier, provisional path appears to contain the target.
    func destination(_ target: URL, for urls: [URL]) -> Destination {
        let folder = folderPath(target)
        var inside = false
        var alreadyThere = !urls.isEmpty
        for url in urls {
            let parent = folderPath(url.deletingLastPathComponent())
            if parent != folder { alreadyThere = false }
            let item = (parent as NSString).appendingPathComponent(url.lastPathComponent)
            if folder == item || folder.hasPrefix(item == "/" ? "/" : item + "/") { inside = true }
        }
        if inside { return .insideSelection }
        return alreadyThere ? .currentFolder : .other
    }

    private func folderPath(_ url: URL) -> String {
        fact(url.path)?.realPath ?? PathSpelling.short(url)
    }

    func redirectedFolder(_ url: URL) -> URL? {
        guard let real = fact(url.path)?.realPath, PathSpelling.short(real) != PathSpelling.short(url.path) else { return nil }
        return URL(filePath: real, directoryHint: .isDirectory)
    }

    /// A pending permissions read allows a provisional cursor. A drop waits for its result.
    func allowsChanges(in folder: URL) -> Bool { fact(folder.path)?.canChangeContents != false }

    enum Location { case sameVolume, differentVolumes, unavailable }

    /// One transfer has one mode. Ask for every source in one pass so a provisional difference
    /// cannot hide a later source from the batch that the drop waits for.
    func location(of urls: [URL], relativeTo target: URL) -> Location {
        // A drop through a link writes to the resolved folder. A dragged link moves as an item itself.
        let destination = resolvedFolder(target)
        var result = Location.sameVolume
        for url in urls {
            let source = fact(url.path)
            guard source?.isVolume != true, allowsChanges(in: url.deletingLastPathComponent()) else { return .unavailable }
            if let source, let destination {
                guard let from = source.identity?.device, let to = destination.identity?.device else { return .unavailable }
                if from != to { result = .differentVolumes }
            } else if DiskOfPath.volume(of: url.path) != DiskOfPath.volume(of: target.path) {
                result = .differentVolumes
            }
        }
        return result
    }

    private func resolvedFolder(_ target: URL) -> Fact? {
        fact(target.path).flatMap { fact($0.realPath) }
    }

    /// Alias originals can be in read-only folders. Ask for their identities without
    /// requiring permission to remove them or comparing the disks.
    func canIdentify(_ sources: [URL], into target: URL) -> Bool {
        if let folder = resolvedFolder(target), folder.identity == nil { return false }
        for source in sources {
            if let original = fact(source.path), original.identity == nil { return false }
        }
        return true
    }

    func selection(of sources: [URL], into target: URL) async -> TransferSelection? {
        guard let path = facts[target.path]?.realPath, let folder = facts[path]?.identity else { return nil }
        return await Self.selection(of: sources, into: folder, using: facts)
    }

    @concurrent private static func selection(of sources: [URL], into folder: FileIdentity,
                                             using facts: [String: Fact]) async -> TransferSelection? {
        var selected: [String: FileIdentity] = [:]
        for source in sources {
            guard !Task.isCancelled else { return nil }
            let key = source.lexicallyStandardized.path
            guard let identity = facts[source.path]?.identity, selected[key] == nil else { return nil }
            selected[key] = identity
        }
        return TransferSelection(sources: selected, folder: folder)
    }

    /// Whether `folder` can be read into; not until that's known.
    func opens(_ folder: URL) -> Bool { fact(folder.path)?.opens == true }

    /// Whether `folder` is a package (an app); taken to be one until that's known.
    func isPackage(_ folder: URL) -> Bool { fact(folder.path)?.isPackage != false }

    /// Whether `url` is a folder that isn't a package or a link; not until that's known.
    func isPlainFolder(_ url: URL) -> Bool { fact(url.path).map { $0.isFolder && !$0.isPackage } ?? false }

    nonisolated static func read(_ paths: [String]) -> [String: Fact] {
        var facts: [String: Fact] = [:]
        for path in paths { facts[path] = readItem(path) }
        return facts
    }

    /// Only a directory or a link can be a folder the drag uses. Avoid asking a share for
    /// permissions and package metadata for every regular file in a large selection.
    nonisolated private static func readItem(_ path: String) -> Fact {
        var info = stat()
        let found = lstat(path, &info) == 0
        let kind = info.st_mode & S_IFMT
        let folder = found && kind == S_IFDIR
        let canBeFolder = folder || (found && kind == S_IFLNK)
        let attributes = canBeFolder ? try? URL(filePath: path).resourceValues(forKeys: [.isPackageKey, .isVolumeKey]) : nil
        return Fact(realPath: RealPath.of(path), identity: found ? FileIdentity.from(info) : nil,
                    opens: canBeFolder && access(path, R_OK | X_OK) == 0,
                    isPackage: attributes?.isPackage == true, isFolder: folder,
                    isVolume: folder && attributes?.isVolume == true,
                    canChangeContents: canBeFolder && access(path, W_OK | X_OK) == 0)
    }
}
