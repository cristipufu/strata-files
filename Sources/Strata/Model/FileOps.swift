import AppKit

/// File system changes with undo. Moves and copies run off the main thread; undo and redo are registered as the
/// inverse operation, which registers its own inverse in turn.
package enum FileOps {
    package typealias Move = (from: URL, to: URL)

    /// An archive opened as a folder is a temporary copy: nothing inside it is changed from Strata.
    package nonisolated static let insideArchiveError = CocoaError(.fileWriteNoPermission, userInfo: [
        NSLocalizedDescriptionKey: String(localized: "Items in a read-only copy (an archive opened as a folder, or a container’s files) can’t be changed. Copy them out first."),
    ])

    /// The filesystem reads separators even when a combining mark joins them into a single Character.
    nonisolated static func validateName(_ name: String) throws {
        guard !name.isEmpty, name != ".", name != "..", !name.unicodeScalars.contains("/") else {
            throw CocoaError(.fileWriteInvalidFileName, userInfo: [NSFilePathErrorKey: name])
        }
        guard !name.unicodeScalars.contains(":"), name.utf8.count <= 255,
              !name.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
            throw CocoaError(.fileWriteInvalidFileName, userInfo: [NSFilePathErrorKey: name])
        }
    }

    nonisolated static func nameTaken(_ name: String, at destination: URL) -> CocoaError {
        CocoaError(.fileWriteFileExists, userInfo: [
            NSFilePathErrorKey: destination.path,
            NSLocalizedDescriptionKey: String(localized: "The name “\(name)” is already taken. Please choose a different name."),
        ])
    }

    package static func rename(_ url: URL, to name: String, undo: UndoManager?, copies: CopyProviders,
                       history: OperationLog) async throws -> URL {
        guard !ReadOnlyCopies.contains(url, copies: copies) else { throw insideArchiveError }
        try validateName(name)
        let destination = url.deletingLastPathComponent().appending(path: name)
        if TransferEngine.exists(destination), destination.path.lowercased() != url.path.lowercased() {
            throw nameTaken(name, at: destination)
        }
        try await move([(from: url, to: destination)], actionName: "Rename", undo: undo, history: history, copies: copies)
        return destination
    }

    package static func move(_ pairs: [Move], actionName: String, undo: UndoManager?, history: OperationLog,
                     copies: CopyProviders) async throws {
        try refuseReadOnly(pairs, copies: copies)
        let landed = LandedFiles()
        let (done, error, identities) = await moveAll(pairs)
        for pair in done { landed.set(identities[pair.to.path], at: pair.to) }
        done.forEach { TransferEngine.hooks.afterLanding?($0.to) }
        let entry = history.recordMove(actionName, done, fileIdentities: await landed.historyKeys(for: done.map(\.to)))
        registerMoveUndo(done, actionName, undo, entry: entry, copies: copies, landed: landed, history: history)
        if let error { throw error }
    }

    /// Moves that are a step of another operation (an undo or redo, a plan's rename through a temporary name): History
    /// keeps one entry per operation and marks it undone instead of growing a row per ⌘Z, so nothing is recorded or
    /// registered.
    package static func moveAsPart(_ pairs: [Move], copies: CopyProviders) async throws {
        try refuseReadOnly(pairs, copies: copies)
        let (done, error, _) = await moveAll(pairs)
        done.forEach { TransferEngine.hooks.afterLanding?($0.to) }
        if let error { throw error }
    }

    /// Nothing inside an archive opened as a folder moves, in or out: it's a temporary copy.
    private static func refuseReadOnly(_ pairs: [Move], copies: CopyProviders) throws {
        guard !pairs.contains(where: { ReadOnlyCopies.contains($0.from, copies: copies) || ReadOnlyCopies.contains($0.to, copies: copies) }) else {
            throw insideArchiveError
        }
    }

    /// Moves each pair in order, stopping at the first error, and returns what moved and the error that stopped it.
    /// Swaps and chains ("a → b" with "b → a", or "1 → 2, 2 → 3") are ordered so each item moves only once the one
    /// whose place it takes has left; a cycle parks one item under a hidden name that keeps its own. They succeed or
    /// fail as a whole: on an error everything moved goes back, and nothing is left under a hidden name. `landed` is
    /// what each moved item is where it went, by that path, read as it moved, away from the main thread.
    @concurrent
    package static func moveAll(_ pairs: [Move]) async -> (done: [Move], error: Error?, landed: [String: FileIdentity]) {
        guard isChain(pairs) else {
            var done: [Move] = [], landed: [String: FileIdentity] = [:]
            for pair in pairs {
                let before = FileIdentity.read(pair.from.path)
                do { try await moveItem(pair.from, pair.to) } catch { return (done, error, landed) }
                done.append(pair)
                landed[pair.to.path] = arrival(of: before, at: pair.to)
            }
            return (done, nil, landed)
        }
        // A chain's items are known before any moves: once one has, another may stand where it was.
        let before = Dictionary(pairs.map { ($0.to.path, FileIdentity.read($0.from.path)) }) { first, _ in first }
        let (done, error) = await moveChain(pairs)
        var landed: [String: FileIdentity] = [:]
        for pair in done { landed[pair.to.path] = arrival(of: before[pair.to.path] ?? nil, at: pair.to) }
        return (done, error, landed)
    }

    /// What an item that was `before` is at `destination` now it's moved there: a move on one disk keeps what it is, so
    /// a file swapped in meanwhile is never taken for it; moved across disks it's a new file, read where it went.
    @concurrent package static func identity(of before: FileIdentity?, movedTo destination: URL) async -> FileIdentity? {
        arrival(of: before, at: destination)
    }

    /// What's at `url` now, read away from the main thread: an item about to move.
    @concurrent package static func identity(beforeMoving url: URL) async -> FileIdentity? { FileIdentity.read(url.path) }

    nonisolated private static func arrival(of before: FileIdentity?, at destination: URL) -> FileIdentity? {
        let now = FileIdentity.read(destination.path)
        guard let before else { return now }
        guard let now, now.device != before.device else { return before }
        return now
    }

    nonisolated private static func moveChain(_ pairs: [Move]) async -> (done: [Move], error: Error?) {
        var executed: [(step: ChainStep, completes: Int?)] = []
        for step in chainSteps(pairs) {
            do {
                try await moveItem(step.from, step.to)
                executed.append((step, step.completes))
            } catch {
                let pair = pairs[step.pair]
                let named = NSError(domain: NSCocoaErrorDomain, code: (error as NSError).code, userInfo: [
                    NSLocalizedDescriptionKey: String(localized: "“\(pair.from.lastPathComponent)” couldn’t be renamed to “\(pair.to.lastPathComponent)”: \(error.localizedDescription)"),
                    NSUnderlyingErrorKey: error,
                ])
                // Back the way it came; whatever can't go back stays where it is, and a parked item comes back beside
                // its name when something has taken it.
                var kept: [Move] = []
                for item in executed.reversed() {
                    if item.step.isParking {
                        if let now = try? await unpark(item.step.to, as: item.step.from), now != item.step.from {
                            kept.insert((from: item.step.from, to: now), at: 0)
                        }
                        continue
                    }
                    if (try? await moveItem(item.step.to, item.step.from)) != nil { continue }
                    if let completed = item.completes { kept.insert(pairs[completed], at: 0) }
                }
                return (kept, named)
            }
        }
        return (executed.compactMap { $0.completes.map { pairs[$0] } }, nil)
    }

    /// One rename of a chain: `completes` is the pair it finishes (nil while an item is parked).
    package nonisolated struct ChainStep: Sendable {
        package let from: URL
        package let to: URL
        /// The pair this step belongs to.
        package let pair: Int
        package let completes: Int?
        package var isParking: Bool { completes == nil }
    }

    /// The order to run `pairs` in: each moves after the one whose place it takes (`blocker`); a cycle is broken by
    /// parking its first item and finishing it last.
    package nonisolated static func chainSteps(_ pairs: [Move]) -> [ChainStep] {
        func key(_ url: URL) -> String { url.lexicallyStandardized.path.lowercased() }
        let bySource = Dictionary(pairs.enumerated().map { (key($0.element.from), $0.offset) }, uniquingKeysWith: { first, _ in first })
        var blocked = [Bool](repeating: false, count: pairs.count)
        // waiting[j]: the pair that goes where pair j is now.
        var waiting = [Int?](repeating: nil, count: pairs.count)
        for (index, pair) in pairs.enumerated() {
            let target = key(pair.to)
            if target != key(pair.from), let other = bySource[target], other != index {
                blocked[index] = true
                waiting[other] = index
            }
        }
        var steps: [ChainStep] = []
        var scheduled = [Bool](repeating: false, count: pairs.count)
        // Chains: start from the item whose new name is free, then the one that takes its old name, and so on.
        for start in pairs.indices where !blocked[start] {
            var next: Int? = start
            while let current = next, !scheduled[current] {
                scheduled[current] = true
                steps.append(ChainStep(from: pairs[current].from, to: pairs[current].to, pair: current, completes: current))
                next = waiting[current]
            }
        }
        // What's left are cycles.
        for start in pairs.indices where !scheduled[start] {
            let parked = parkingName(for: pairs[start].from)
            steps.append(ChainStep(from: pairs[start].from, to: parked, pair: start, completes: nil))
            scheduled[start] = true
            var next = waiting[start]
            while let current = next, !scheduled[current] {
                scheduled[current] = true
                steps.append(ChainStep(from: pairs[current].from, to: pairs[current].to, pair: current, completes: current))
                next = waiting[current]
            }
            steps.append(ChainStep(from: parked, to: pairs[start].to, pair: start, completes: start))
        }
        return steps
    }

    /// Brings an item parked under a hidden name (`parkingName`) back by `original`'s name, or by the first free one
    /// beside it ("Photo 2.jpg") when something has taken that: never replacing anything. Throws when it can't, and
    /// the item stays parked.
    @concurrent
    package static func unpark(_ parked: URL, as original: URL) async throws -> URL {
        try Archiver.place(parked, in: original.deletingLastPathComponent(), as: original.lastPathComponent)
    }

    /// Keep the original name recognizable if interrupted. An ungrouped folder can receive new files
    /// while its members move out, so its temporary name must stay visible.
    package nonisolated static func parkingName(for url: URL, hidden: Bool = true) -> URL {
        let prefix = (hidden ? ".strata-" : "strata-") + UUID().uuidString.prefix(8).lowercased() + "-"
        var name = url.lastPathComponent
        while !name.isEmpty, (prefix + name).utf8.count > 255 { name.removeLast() }
        return url.deletingLastPathComponent().appending(path: prefix + name)
    }

    /// Whether an item goes where another one is now (a swap or a chain of renames).
    package nonisolated static func isChain(_ pairs: [Move]) -> Bool {
        func key(_ url: URL) -> String { url.lexicallyStandardized.path.lowercased() }
        let sources = Set(pairs.map { key($0.from) })
        return pairs.contains { key($0.to) != key($0.from) && sources.contains(key($0.to)) }
    }

    /// A translated piece of a file name ("untitled folder", " copy"), or the English one when the translation can't be
    /// part of a name: translations come from language files anyone can contribute, and a "/" or ".." in one must never
    /// place an item somewhere else (nor a leading "." hide it).
    package nonisolated static func nameText(_ translated: String, english: String) -> String {
        let trimmed = translated.trimmingCharacters(in: .whitespaces)
        let unsafe = translated.unicodeScalars.contains("/") || translated.unicodeScalars.contains(":")
            || translated.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) || $0 == "\u{0}" }
        // Nor "~…", which a plan would read as a path in your home folder.
        guard !unsafe, !trimmed.isEmpty, trimmed.unicodeScalars.first != ".", trimmed.unicodeScalars.first != "~",
              translated.utf8.count <= 100 else { return english }
        return translated
    }

    package static func newFolder(in directory: URL, undo: UndoManager?, copies: CopyProviders,
                          history: OperationLog) throws -> URL {
        guard !ReadOnlyCopies.contains(directory, copies: copies) else { throw insideArchiveError }
        let name = nameText(String(localized: "untitled folder", comment: "Name of a new folder, as Finder names it"),
                            english: "untitled folder")
        let url = available(directory.appending(path: name), copyStyle: false)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        let landed = LandedFiles([url])
        recordNewFolder(url, landed: landed, keys: landed.historyKeysNow(for: [url]), undo: undo, copies: copies, history: history)
        return url
    }

    /// A typed name belongs inside the chosen folder. An occupied name is an error, never a numbered alternative.
    package static func newFolder(named name: String, inside folder: ChosenFile, undo: UndoManager?,
                                  copies: CopyProviders, history: OperationLog) async throws -> URL {
        guard !ReadOnlyCopies.contains(folder.url, copies: copies) else { throw insideArchiveError }
        guard !Trash.isTrash(folder.url), !Trash.isInTrash(folder.url) else { throw CocoaError(.fileWriteNoPermission) }
        try validateName(name)
        let url = folder.url.appending(path: name)
        let identity = try await createFolder(named: name, inside: folder)
        let landed = LandedFiles()
        landed.set(identity, at: url)
        recordNewFolder(url, landed: landed, keys: await landed.historyKeys(for: [url]), undo: undo, copies: copies, history: history)
        return url
    }

    /// Use the same verified descriptor for creation and the ownership check. A lost identity disables Undo.
    @concurrent private static func createFolder(named name: String, inside folder: ChosenFile) async throws -> FileIdentity? {
        try folder.withDescriptor { directory, info in
            guard info.st_mode & S_IFMT == S_IFDIR else { throw POSIXError(.ENOTDIR) }
            try Task.checkCancellation()
            guard mkdirat(directory, name, 0o777) == 0 else {
                let code = errno
                if code == EEXIST { throw nameTaken(name, at: folder.url.appending(path: name)) }
                throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }
            var created = stat()
            guard fstatat(directory, name, &created, AT_SYMLINK_NOFOLLOW) == 0,
                  created.st_mode & S_IFMT == S_IFDIR else { return nil }
            return FileIdentity.from(created)
        }
    }

    private static func recordNewFolder(_ url: URL, landed: LandedFiles, keys: [String: String], undo: UndoManager?,
                                        copies: CopyProviders, history: OperationLog) {
        let entry = history.recordCreate("New Folder", [url], fileIdentities: keys)
        registerTrashUndo([url], "New Folder", undo, entry: entry, landed: landed, copies: copies, history: history)
    }

    /// File ▸ New File: an empty "untitled.txt" (`ext` is Settings' extension, "" for none), "untitled 2.txt" when that's
    /// taken. Never over anything: the name is claimed only while nothing is there, not even a link.
    package static func newFile(in directory: URL, extension ext: String, undo: UndoManager?, copies: CopyProviders,
                        history: OperationLog) throws -> URL {
        guard !ReadOnlyCopies.contains(directory, copies: copies) else { throw insideArchiveError }
        let name = newFileName(extension: ext)
        var url = available(directory.appending(path: name), copyStyle: false)
        for attempt in 0... {
            do {
                try Data().write(to: url, options: .withoutOverwriting)
                break
            } catch CocoaError.fileWriteFileExists where attempt < 20 {
                // Something took the name meanwhile: the next free one.
                url = available(directory.appending(path: name), copyStyle: false)
            }
        }
        let landed = LandedFiles([url])
        let entry = history.recordCreate("New File", [url], fileIdentities: landed.historyKeysNow(for: [url]))
        registerTrashUndo([url], "New File", undo, entry: entry, landed: landed, copies: copies, history: history)
        return url
    }

    /// What New File calls a file: "untitled.txt", "untitled" with no extension. `stem` replaces "untitled" ("untitled 2").
    package nonisolated static func newFileName(extension ext: String, stem: String? = nil) -> String {
        let base = stem ?? nameText(String(localized: "untitled", comment: "Name of a new empty file, before its extension: “untitled.txt”"),
                                    english: "untitled")
        return ext.isEmpty ? base : base + "." + ext
    }

    /// An extension for new files as typed in Settings ("txt", ".md", " TXT "), without its dot; nil when it can't be one.
    /// Letters, digits, "-", "_" and "+" only: no dots, slashes or spaces, so a new file is always one plain name.
    package nonisolated static func newFileExtension(_ typed: String) -> String? {
        var text = typed.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix(".") { text.removeFirst() }
        guard text.utf8.count <= 32,
              text.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || "-_+".unicodeScalars.contains($0) }) else { return nil }
        return text
    }

    /// With `record: false` the trashing is part of another operation (undoing a copy, say): its undo then marks
    /// History entry `entry` as `marksUndone` once it has worked. Returns where the items went.
    @discardableResult
    package static func trash(_ urls: [URL], undo: UndoManager?, record: Bool = true, entry: UUID? = nil,
                      marksUndone: Bool = true, copies: CopyProviders, history: OperationLog,
                      volume: RemovalVolume.Reader = RemovalVolume.read) throws -> [Move] {
        let chosen = Self.outermost(urls).filter { Self.canTrash($0, copies: copies) }
        if let refusal = RemovalVolume.refusal(in: chosen, read: volume) { throw refusal }
        var moved: [Move] = []
        let landed = LandedFiles()
        defer {
            let logged = record ? history.recordMove("Move to Trash", moved, fileIdentities: landed.historyKeysNow(for: moved.map(\.to))) : entry
            registerMoveUndo(moved, "Move to Trash", undo, entry: logged, copies: copies, marksUndone: record ? true : marksUndone, landed: landed, history: history)
            if !moved.isEmpty { Sounds.movedToTrash() }
        }
        for url in chosen {
            var result: NSURL?
            try FileManager.default.trashItem(at: url, resultingItemURL: &result)
            if let result {
                moved.append((from: url, to: result as URL))
                landed.record([result as URL])
            }
        }
        return moved
    }

    /// Removes owned, empty folders innermost first. Read and remove Finder's records relative to the opened folder,
    /// never through a link or a reused path. Failed reads leave the folder alone; removal is always nonrecursive.
    package nonisolated static func removeEmptyFolders(_ folders: [URL], identities: [String: FileIdentity]) {
        for folder in folders.sorted(by: { $0.path.count > $1.path.count }) {
            guard let expected = identities[folder.path] else { continue }
            let parent = open(folder.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard parent >= 0 else { continue }
            defer { close(parent) }
            let fd = openat(parent, folder.lastPathComponent, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { continue }
            defer { close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0, FileIdentity.from(info) == expected else { continue }
            let copy = fcntl(fd, F_DUPFD_CLOEXEC, 0)
            guard copy >= 0 else { continue }
            guard let listing = fdopendir(copy) else { close(copy); continue }
            defer { closedir(listing) }
            var records = false, empty = true
            while true {
                errno = 0
                guard let entry = readdir(listing) else {
                    if errno != 0 { empty = false }
                    break
                }
                guard let name = DirectoryEntryName.read(entry) else { empty = false; break }
                if name == ".DS_Store" { records = true }
                else if name != "." && name != ".." { empty = false; break }
            }
            guard empty, fstatat(parent, folder.lastPathComponent, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  FileIdentity.from(info) == expected else { continue }
            if records { unlinkat(fd, ".DS_Store", 0) }
            guard fstatat(parent, folder.lastPathComponent, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  FileIdentity.from(info) == expected else { continue }
            unlinkat(parent, folder.lastPathComponent, AT_REMOVEDIR)
        }
    }

    /// Items that couldn't go to the Trash because their disk has none (network shares, some external disks).
    package nonisolated struct NoTrash: LocalizedError {
        package enum Reason { case unsupported, denied }

        package let items: [ChosenFile.Snapshot]
        package let reason: Reason

        init(items: [ChosenFile.Snapshot], reason: Reason = .unsupported) {
            self.items = items
            self.reason = reason
        }
        package var urls: [URL] { items.map(\.url) }

        /// A “not a folder” error can refer to any path component. Only a file at the disk's Trash explains it.
        static func explains(_ error: CocoaError, for item: URL) -> Bool {
            if error.code == .featureUnsupported { return true }
            guard error.code == .fileWriteUnknown,
                  let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError,
                  underlying.domain == NSOSStatusErrorDomain, underlying.code == Int(errFSNotAFolder) else { return false }
            return Trash.hasObstructedRoot(for: item)
        }

        package var errorDescription: String? {
            if reason == .denied { return String(localized: "Strata Files can’t access the Trash on this disk.") }
            return String(localized: "The disk has no Trash.", comment: "Error when a disk cannot move files to the Trash")
        }
    }

    /// Moves `urls` to the Trash off the main thread (a big selection or a slow disk would freeze the window), then
    /// records and registers undo like `trash`. Items on disks without a Trash come back in `NoTrash`.
    package static func trashInBackground(_ urls: [URL], undo: UndoManager?, copies: CopyProviders, history: OperationLog,
                                         volume: RemovalVolume.Reader? = nil,
                                         move: @escaping @Sendable (URL) throws -> URL? = nativeTrash) async throws {
        let (moved, identities, failure) = await trashItems(urls, copies: copies, volume: volume, move: move)
        let landed = LandedFiles()
        for (move, identity) in zip(moved, identities) { landed.set(identity, at: move.to) }
        let entry = history.recordMove("Move to Trash", moved, fileIdentities: await landed.historyKeys(for: moved.map(\.to)))
        registerMoveUndo(moved, "Move to Trash", undo, entry: entry, copies: copies, landed: landed, history: history)
        if !moved.isEmpty { Sounds.movedToTrash() }
        if let failure { throw failure }
    }

    /// `trash` for part of an undo under way: each item goes to the Trash away from the main thread only if `owns` says
    /// it's still the one the operation left there, asked just before it goes. It stops at the first failure, a disk
    /// without a Trash included, and returns what went, what each is in the Trash (read as it lands) and that failure;
    /// nothing is recorded or registered.
    package static func trashForUndo(_ urls: [URL], owns: @escaping @Sendable (URL) -> Bool, copies: CopyProviders,
                                    recovery: ReplacementRecovery? = nil, replacements: [HistoryMove] = [],
                                    volume: @escaping RemovalVolume.Reader = RemovalVolume.read) async
        -> (moved: [Move], identities: [FileIdentity?], failure: Error?) {
        let result = await trashOwned(urls, owns: owns, copies: copies, recovery: recovery, replacements: replacements, volume: volume)
        if !result.moved.isEmpty { Sounds.movedToTrash() }
        return result
    }

    @concurrent
    private static func trashOwned(_ urls: [URL], owns: @Sendable (URL) -> Bool, copies: CopyProviders,
                                   recovery: ReplacementRecovery?, replacements: [HistoryMove],
                                   volume: RemovalVolume.Reader) async
        -> (moved: [Move], identities: [FileIdentity?], failure: Error?) {
        var moved: [Move] = []
        var identities: [FileIdentity?] = []
        // Owned first: a copy inside a folder put in another's place is still the operation's own.
        let chosen = outermost(urls.filter(owns)).filter { canTrash($0, copies: copies) && owns($0) }
        if let refusal = RemovalVolume.refusal(in: chosen, read: volume) { return ([], [], refusal) }
        var backups: [String: URL] = [:]
        for pair in replacements {
            let backup = URL(fileURLWithPath: pair.to)
            if ReplacementRecovery.id(for: backup) != nil { backups[pair.from] = backup }
        }
        for url in chosen {
            do {
                if let backup = backups[url.path], let recovery {
                    guard owns(url) else { continue }
                    let identity = FileIdentity.read(url.path)
                    let saved = try recovery.parkForUndo(url, backup: backup)
                    moved.append((from: url, to: saved))
                    identities.append(identity)
                    continue
                }
                if let result = try moveToTrash(url, when: owns) {
                    moved.append((from: url, to: result))
                    identities.append(FileIdentity.read(result.path))
                }
            } catch {
                return (moved, identities, error)
            }
        }
        return (moved, identities, nil)
    }

    /// Whether `url` is a whole disk, however it's reached (a link in its path included): asked of the item itself, so
    /// read where the decision is made, away from the main thread.
    package nonisolated static func isWholeDisk(_ url: URL) -> Bool {
        // Asked of a URL of its own: one keeps the values it was told, and a disk may be mounted at the path since.
        (try? URL(filePath: url.path).resourceValues(forKeys: [.isVolumeKey]))?.isVolume == true
    }

    /// A selection holding a whole disk: refused as a whole, before anything moves. Said as the system says an
    /// operation isn't permitted.
    package nonisolated struct HoldsADisk: LocalizedError {
        package init() {}
        package nonisolated var errorDescription: String? { POSIXError(.EPERM).localizedDescription }
    }

    /// What Move to Trash takes of `urls`: each once, outermost, those `canTrash` allows; nil when one is a whole disk,
    /// which refuses them all up front.
    package nonisolated static func trashable(_ urls: [URL], copies: CopyProviders) -> [URL]? {
        let chosen = outermost(urls)
        guard !chosen.contains(where: isWholeDisk) else { return nil }
        return chosen.filter { canTrash($0, copies: copies) }
    }

    /// Whether Move to Trash may take `url`. Never a Trash itself, nor what's already in one (trashing it again would
    /// lose where it came from), however either's path is spelled; nor anything inside an archive opened as a folder
    /// (a temporary copy). A link to a Trash is only a link.
    package nonisolated static func canTrash(_ url: URL, copies: CopyProviders) -> Bool {
        !Trash.isTrash(anySpelling: url) && !Trash.isInTrash(url) && !Trash.isInTrash(url.resolvingSymlinksInPath())
            && !ReadOnlyCopies.contains(url, copies: copies)
    }

    /// `canTrash` judged by how `url` is spelled, without the disk: for menus, drags and the Inspector as they're shown.
    /// Move to Trash checks `canTrash(_:copies:)`, which follows links, as it goes.
    package nonisolated static func canTrash(spelled url: URL, copies: CopyProviders) -> Bool {
        !Trash.isTrash(url) && !Trash.isInTrash(url) && !ReadOnlyCopies.contains(url, copies: copies)
    }

    /// `urls` in order without duplicates or items inside another of them, keeping each item's original URL spelling.
    package nonisolated static func outermost(_ urls: [URL]) -> [URL] {
        guard urls.count > 1 else { return urls }
        // Check the few ancestors of each name, even for Select All. Distinct UTF-8 spellings can coexist on disk.
        let paths = urls.map(FilePathKey.init)
        let selected = Set(paths)
        var seen = Set<FilePathKey>()
        return zip(urls, paths).compactMap { url, path in
            guard seen.insert(path).inserted else { return nil }
            var ancestor = path.spelling
            while ancestor != "/" && !ancestor.isEmpty {
                ancestor = (ancestor as NSString).deletingLastPathComponent
                if selected.contains(FilePathKey(ancestor)) { return nil }
            }
            return url
        }
    }

    private nonisolated static func moveToTrash(_ url: URL, when owns: (URL) -> Bool) throws -> URL? {
        let original = ChosenFile.Snapshot.capture(url)
        guard owns(url) else { return nil }
        do {
            return try nativeTrash(url)
        } catch let error as CocoaError {
            guard let original, NoTrash.explains(error, for: url) else { throw error }
            throw NoTrash(items: [original])
        }
    }

    private nonisolated static func nativeTrash(_ url: URL) throws -> URL? {
        var result: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &result)
        return result as URL?
    }

    @concurrent
    private static func trashItems(_ urls: [URL], copies: CopyProviders, volume: RemovalVolume.Reader?,
                                   move: @Sendable (URL) throws -> URL?) async
        -> (moved: [Move], identities: [FileIdentity?], failure: Error?) {
        var moved: [Move] = []
        var identities: [FileIdentity?] = []
        var noTrash: [ChosenFile.Snapshot] = []
        var reason = NoTrash.Reason.unsupported
        var mounts: [FilePathKey: URL] = [:]
        var deniedRoots: Set<FilePathKey> = []
        guard let urls = trashable(urls, copies: copies) else { return ([], [], HoldsADisk()) }
        // statfs asks only about the parent. Share its answer among siblings for this command.
        var parents: [FilePathKey: RemovalVolume] = [:]
        func readVolume(_ item: URL) -> RemovalVolume {
            if let volume { return volume(item) }
            let key = FilePathKey(item.deletingLastPathComponent().path)
            if let known = parents[key] { return known }
            let result = RemovalVolume.read(item)
            parents[key] = result
            return result
        }
        if let refusal = RemovalVolume.refusal(in: urls, read: readVolume, mounted: { mounts[FilePathKey($0)] = $1 }) {
            return ([], [], refusal)
        }
        for url in urls {
            let original = ChosenFile.Snapshot.capture(url)
            do {
                if let result = try move(url) {
                    moved.append((from: url, to: result))
                    identities.append(FileIdentity.read(result.path))
                }
            } catch {
                let root = mounts[FilePathKey(url)]
                let unsupported = (error as? CocoaError).map { NoTrash.explains($0, for: url) } == true
                guard unsupported || (root != nil && Trash.unavailable(error)),
                      let original, let item = try? original.reopen() else { return (moved, identities, error) }
                do {
                    if let root,
                       let result = try await Trash.move(item, on: root, deniedRoots: &deniedRoots) {
                        moved.append((from: url, to: result))
                        identities.append(item.identity)
                        continue
                    }
                } catch {
                    return (moved, identities, error)
                }
                noTrash.append(original)
                if !unsupported { reason = .denied }
            }
        }
        return (moved, identities, noTrash.isEmpty ? nil : NoTrash(items: noTrash, reason: reason))
    }

    /// `name 2.txt`, `name 3.txt`… or Finder's `name copy.txt`, `name copy 2.txt`… for copies next to the original.
    package nonisolated static func available(_ url: URL, copyStyle: Bool) -> URL {
        let fm = FileManager.default
        // lstat-based: a dangling symlink still takes the name.
        guard TransferEngine.exists(url) else { return url }
        let directory = url.deletingLastPathComponent()
        var isDir: ObjCBool = false
        fm.fileExists(atPath: url.path, isDirectory: &isDir)
        let isPlainFolder = isDir.boolValue && !NSWorkspace.shared.isFilePackage(atPath: url.path)
        var n = 1
        while true {
            let suffix = !copyStyle ? " \(n + 1)"
                : n == 1 ? nameText(String(localized: " copy", comment: "Added to a duplicate’s name like Finder: “Report copy.pdf”. Keep the leading space."),
                                    english: " copy")
                // The number stays plain digits ("copy 2"), whatever the region: it's part of a name on disk.
                : nameText(String(localized: " copy \(String(n))", comment: "Added to a later duplicate’s name like Finder: “Report copy 2.pdf”. Keep the leading space."),
                           english: " copy \(n)")
            let candidate = directory.appending(path: name(url.lastPathComponent, adding: suffix,
                                                           keepingExtension: !isPlainFolder))
            if !TransferEngine.exists(candidate) { return candidate }
            n += 1
        }
    }

    /// `name` with `suffix` before its extension, as Finder names a copy ("Report 2.pdf", "Report copy.pdf"). A plain
    /// folder's name has no extension to keep, an extension over 64 bytes isn't one, and the part before the suffix gives
    /// way, whole characters at a time, so the name fits its 255 bytes.
    package nonisolated static func name(_ name: String, adding suffix: String, keepingExtension: Bool) -> String {
        let found = keepingExtension ? (name as NSString).pathExtension : ""
        let ext = found.utf8.count <= 64 ? found : ""
        let base = ext.isEmpty ? name : (name as NSString).deletingPathExtension
        let tail = suffix + (ext.isEmpty ? "" : "." + ext)
        return TransferEngine.fitting(base, maxBytes: max(1, 255 - tail.utf8.count)) + tail
    }

    /// Publishing an edited copy captures its identity from the open output before its new name is visible.
    package static func recordExport(_ url: URL, identity: FileIdentity, undo: UndoManager?, copies: CopyProviders,
                                     history: OperationLog) async {
        let landed = LandedFiles()
        landed.set(identity, at: url)
        let keys = await landed.historyKeys(for: [url])
        let entry = history.recordCreate("Copy", [url], fileIdentities: keys)
        registerTrashUndo([url], "Copy", undo, entry: entry, landed: landed, copies: copies, history: history)
    }

    /// Undo for something just made: it goes to the Trash; redoing brings it back. History follows both.
    private static func registerTrashUndo(_ created: [URL], _ actionName: String, _ undo: UndoManager?, entry: UUID?,
                                          landed: LandedFiles, copies: CopyProviders, history: OperationLog) {
        guard !created.isEmpty else { return }
        register(actionName, undo) { undo in
            do {
                let made = created.filter(landed.holdsNow)
                guard !made.isEmpty else { return }
                try trash(made, undo: undo, record: false, entry: entry, marksUndone: false, copies: copies, history: history)
                if let entry { history.setUndone(entry, true) }
            } catch {
                reportUndoFailure(actionName, error)
            }
        }
    }

    /// ⌘Z couldn't put things back (something now sits where an item would return, say): say so rather than fail
    /// silently.
    package static func reportUndoFailure(_ actionName: String, _ error: Error) {
        let alert = NSAlert()
        alert.messageText = String(localized: "Couldn’t undo “\(OperationLog.displayName(actionName))”")
        alert.informativeText = error.localizedDescription
        if let window = NSApp.keyWindow { alert.beginSheetModal(for: window) } else { alert.runModal() }
    }

    /// Registers, in the current undo group, flipping History entry `id` to `undone` (and back on redo), so the
    /// History window agrees with ⌘Z and ⇧⌘Z.
    package static func registerLogMark(_ id: UUID, undone: Bool, _ undo: UndoManager, history: OperationLog) {
        undo.registerUndo(withTarget: undo) { undo in
            MainActor.assumeIsolated {
                history.setUndone(id, undone)
                registerLogMark(id, undone: !undone, undo, history: history)
            }
        }
    }

    static func register(_ actionName: String, _ undo: UndoManager?, _ handler: @escaping (UndoManager) -> Void) {
        guard let undo else { return }
        undo.registerUndo(withTarget: undo) { target in
            MainActor.assumeIsolated { handler(target) }
        }
        undo.setActionName(OperationLog.displayName(actionName))
    }

    /// ⌘Z and ⇧⌘Z work that moves items, done one step at a time in the order pressed, however quickly: each step
    /// finds the items where the one before left them (`undoWork` is the latest; tests wait for it).
    package static var undoWork: Task<Void, Never>?

    /// Runs `work` after every undo and redo step before it.
    @discardableResult
    package static func afterUndoWork(_ work: @escaping () async -> Void) -> Task<Void, Never> {
        let previous = undoWork
        let task = Task {
            await previous?.value
            await work()
        }
        undoWork = task
        return task
    }

    /// Undo for completed moves: move the items back, those still where they went. The inverse is registered right
    /// away, inside the undo handler, so it lands on the redo stack (registering it later from a task would put it
    /// back on the undo stack); the moves run after the steps before (`undoWork`) and take only what's still where
    /// they left it (`landed`, recorded as each lands). History entry `entry` is marked `marksUndone` only once the
    /// moves have worked (the inverse flips it back). Containers made for the operation are recreated before Redo
    /// and removed after Undo only while their recorded identities still match and they are empty.
    package static func registerMoveUndo(_ moves: [Move], _ actionName: String, _ undo: UndoManager?, entry: UUID? = nil,
                                 copies: CopyProviders, marksUndone: Bool = true, containers: CreatedFolders.Change = .none,
                                 landed: LandedFiles? = nil, history: OperationLog, replacements: [HistoryMove] = []) {
        guard !moves.isEmpty else { return }
        let landed = landed ?? LandedFiles(moves.map(\.to))
        register(actionName, undo) { undo in
            let returned = LandedFiles()
            afterUndoWork {
                guard let access = try? await history.recovery.access(for: replacements) else { return }
                defer { withExtendedLifetime(access) {} }
                let held = Set(await landed.holding(moves.map(\.to)).map(\.path))
                let back = moves.filter { held.contains($0.to.path) }.reversed().map { (from: $0.to, to: $0.from) }
                guard !back.isEmpty else { return }
                do {
                    guard !back.contains(where: { ReadOnlyCopies.contains($0.from, copies: copies) || ReadOnlyCopies.contains($0.to, copies: copies) }) else {
                        throw insideArchiveError
                    }
                    try await containers.prepare()
                    if let entry { history.updateContainerIdentities(entry, containers.historyIdentities) }
                    let (done, error, identities) = await moveAll(back)
                    done.forEach { returned.set(identities[$0.to.path], at: $0.to) }
                    await containers.finish()
                    if let error { throw error }
                    if let entry { history.setUndone(entry, marksUndone) }
                } catch {
                    reportUndoFailure(actionName, error)
                }
            }
            registerMoveUndo(moves.reversed().map { (from: $0.to, to: $0.from) }, actionName, undo, entry: entry, copies: copies,
                             marksUndone: !marksUndone, containers: containers.inverse, landed: returned, history: history, replacements: replacements)
        }
    }

    @concurrent
    private static func moveItem(_ from: URL, _ to: URL) async throws {
        try FileManager.default.moveItem(at: from, to: to)
    }
}
