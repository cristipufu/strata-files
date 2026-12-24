import Darwin
import CoreServices
import Foundation
import Synchronization

/// Writes listings and fetched files into a copy. Every step works relative to an open folder descriptor and never
/// follows a link, so nothing lands outside the copy whatever a container's names and links say.
package nonisolated enum CopyWriter {
    private static let tempPrefix = ".strata-fetch-"

    static func acceptsName(_ name: String) -> Bool {
        ContainerCopies.isSafeName(name) && !name.hasPrefix(tempPrefix)
    }

    /// Whether a listed file is fetched with its listing: small, world-readable (a secret only its owner may read waits
    /// until it's opened), and within the folder's budget.
    package static func fetchesEagerly(size: Int64, mode: UInt32, bytes: Int64, count: Int) -> Bool {
        let (nextBytes, overflow) = bytes.addingReportingOverflow(size)
        return size >= 0 && size <= ContainerFiles.eagerFileSize && mode & 0o004 != 0
            && !overflow && nextBytes <= ContainerFiles.eagerFolderBytes && count < ContainerFiles.eagerFolderCount
    }

    /// How the disk of the folder open at `fd` compares names: two names that fold the same are one item there. Linux
    /// tells `Foo` from `foo`; a Mac's disk usually doesn't.
    package static func folding(in fd: Int32) -> @Sendable (String) -> String {
        if fpathconf(fd, _PC_CASE_SENSITIVE) == 1 { return { $0 } }
        return { $0.decomposedStringWithCanonicalMapping.lowercased() }
    }

    /// Makes the Containers `folder` match `containers`. A Compose project's containers go in a folder named after the
    /// project; the rest stay beside those. Returns the folders to discard: containers gone, and ones made again under
    /// the same name (made afresh after). A container that moved into its project keeps the files already fetched.
    package static func syncContainers(_ containers: [ContainerInfo], engine: ContainerEngine, in folder: URL,
                               copies: ContainerCopyStore) throws -> [URL] {
        let fd = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
        defer { close(fd) }
        let folded = folding(in: fd)
        let (loose, byStack) = grouped(containers, folded: folded)
        var sync = ContainerFolderSync(engine: engine, folder: folder, fd: fd, copies: copies, folded: folded)
        var keep = Set<String>()
        for container in loose { sync.place(container, in: fd, at: folder, keeping: &keep) }
        for (key, stack) in byStack {
            sync.syncProject(key, named: stack.project, members: stack.members, keeping: &keep)
        }
        for name in DirectoryEntryName.names(inFolder: fd) where !keep.contains(folded(name)) {
            sync.gone.append(folder.appending(path: name, directoryHint: .isDirectory))
        }
        return sync.gone
    }

    /// The containers that stay beside the projects, and each project's, by its name as the disk sees it: projects
    /// whose names differ only in case share one folder (named the first way seen) rather than one of them going
    /// missing. A project named like a container on its own stays beside the stacks.
    private static func grouped(_ containers: [ContainerInfo], folded: (String) -> String)
        -> (loose: [ContainerInfo], byStack: [String: (project: String, members: [ContainerInfo])]) {
        let looseNames = Set(containers.compactMap { container -> String? in
            guard ContainerCopies.stackName(container) == nil, ContainerCopies.isContainerName(container.name) else { return nil }
            return folded(container.name)
        })
        var byStack: [String: (project: String, members: [ContainerInfo])] = [:]
        var loose: [ContainerInfo] = []
        for container in containers where ContainerCopies.isContainerName(container.name) {
            if let project = ContainerCopies.stackName(container), !looseNames.contains(folded(project)) {
                byStack[folded(project), default: (project, [])].members.append(container)
            } else {
                loose.append(container)
            }
        }
        return (loose, byStack)
    }

    /// One pass making the Containers folder (open as `fd`) match its containers: the folders it finds to discard.
    private struct ContainerFolderSync {
        let engine: ContainerEngine
        let folder: URL
        let fd: Int32
        let copies: ContainerCopyStore
        let folded: (String) -> String
        var gone: [URL] = []

        /// Records `container` in `parent` once; a folder of that name holding another container's copy is discarded
        /// instead, to be made afresh next time.
        mutating func place(_ container: ContainerInfo, in parent: Int32, at parentURL: URL, keeping: inout Set<String>) {
            guard keeping.insert(folded(container.name)).inserted else { return }
            if let recorded = ContainerCopies.recordedSource(container.name, in: parent), recorded.id != container.id {
                gone.append(parentURL.appending(path: container.name, directoryHint: .isDirectory))
                return
            }
            try? copies.record(container, on: engine, in: parent, folder: parentURL)
        }

        /// A project's folder with its containers in it. The project name may already be a container folder: that
        /// container is moved aside when it belongs inside the project. Otherwise it's a container that's gone,
        /// renamed or now in another project (a container with that name still on its own keeps it: see `grouped`),
        /// so it's discarded and the next pass makes the project's folder; until then its containers stay beside the
        /// stacks.
        mutating func syncProject(_ key: String, named project: String, members: [ContainerInfo], keeping keep: inout Set<String>) {
            guard keep.insert(key).inserted else { return }
            var held: String?
            if let recorded = ContainerCopies.recordedSource(project, in: fd) {
                let movesIn = members.contains { $0.id == recorded.id && $0.name == project }
                guard movesIn else {
                    gone.append(folder.appending(path: project, directoryHint: .isDirectory))
                    for container in members where folded(container.name) != key {
                        place(container, in: fd, at: folder, keeping: &keep)
                    }
                    return
                }
                held = moveAside(project)
            }
            mkdirat(fd, project, 0o755)
            let child = openat(fd, project, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard child >= 0 else { return }
            defer { close(child) }
            let stack = folder.appending(path: project, directoryHint: .isDirectory)
            if let held {
                if renameat(fd, held, child, project) == 0 {
                    copies.forget(folder.appending(path: held).lexicallyStandardized.path)
                }
            }
            var keepChild = Set<String>()
            for container in members {
                bringDown(container, from: fd, to: child, stack: stack, engineFolder: folder, copies: copies)
                place(container, in: child, at: stack, keeping: &keepChild)
            }
            for name in DirectoryEntryName.names(inFolder: child) where !keepChild.contains(folded(name)) {
                gone.append(stack.appending(path: name, directoryHint: .isDirectory))
            }
        }

        /// The container folder in the project's place, renamed out of the way to go inside the project's folder:
        /// the name it's held under.
        private func moveAside(_ project: String) -> String? {
            let temp = ".hold-" + String(UUID().uuidString.prefix(8))
            guard renameat(fd, project, fd, temp) == 0 else { return nil }
            copies.forget(folder.appending(path: project).lexicallyStandardized.path)
            return temp
        }
    }

    /// Moves a container's folder from the engine's folder into its project, when an older layout left it there.
    private static func bringDown(_ container: ContainerInfo, from engineFD: Int32, to stackFD: Int32, stack: URL, engineFolder: URL,
                                  copies: ContainerCopyStore) {
        var info = stat()
        guard fstatat(stackFD, container.name, &info, AT_SYMLINK_NOFOLLOW) != 0 else { return }
        guard fstatat(engineFD, container.name, &info, AT_SYMLINK_NOFOLLOW) == 0,
              info.st_mode & S_IFMT == S_IFDIR else { return }
        guard let recorded = ContainerCopies.recordedSource(container.name, in: engineFD), recorded.id == container.id else { return }
        guard renameat(engineFD, container.name, stackFD, container.name) == 0 else { return }
        copies.forget(engineFolder.appending(path: container.name).lexicallyStandardized.path)
    }

    /// Permissions, paths and background downloads all belong to the same selection of entries.
    package struct Applied: Sendable {
        var visible: [ListedEntry] = []
        var eager: [URL] = []
        var fetched: [URL] = []
        var removedFolders: Set<String> = []
    }

    /// Match each name once by the copy's disk rules. Only identical server spellings can
    /// reuse the previous file's bytes or the previous folder's children.
    private nonisolated final class PreviousNames {
        private(set) var unused: [String: String] = [:]

        init(in fd: Int32, folded: (String) -> String) {
            for name in DirectoryEntryName.names(inFolder: fd) { unused[folded(name)] = name }
        }

        func replaced(by name: String, key: String) -> String? {
            guard let stored = unused.removeValue(forKey: key), !stored.utf8.elementsEqual(name.utf8) else { return nil }
            return stored
        }
    }

    /// Makes `folder` match `entries`: folders and links made, files as placeholders (or written, from `contents`),
    /// items no longer there removed. Names the copy's disk can't tell apart from an earlier one are left out. A link
    /// leading to a folder gets that folder made (empty, inside `top`) so it shows and opens as one.
    package static func apply(_ entries: [ListedEntry], contents: [FilePathKey: Data], to folder: URL, containerPath: String, top: URL? = nil,
                      expected: FileIdentity? = nil) throws -> Applied {
        let fd = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
        if let expected {
            var opened = stat()
            guard fstat(fd, &opened) == 0, FileIdentity.from(opened) == expected else { close(fd); throw POSIXError(.ESTALE) }
        }
        let folded = folding(in: fd)
        defer {
            // Writing in it changed its date; the container's comes back.
            restoreTimes(fd)
            close(fd)
        }
        let topFD = top.map { open($0.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) } ?? -1
        defer { if topFD >= 0 { close(topFD) } }
        let existing = PreviousNames(in: fd, folded: folded)
        var listed = Set<String>()
        var result = Applied()
        var eagerBytes: Int64 = 0
        let base = containerPath == "/" ? "" : containerPath
        for entry in entries where acceptsName(entry.name) {
            let name = entry.name, key = folded(name)
            guard entry.kind != .other, listed.insert(key).inserted else { continue }
            if let stored = existing.replaced(by: name, key: key) {
                try discard(stored, in: fd, result: &result)
            }
            var info = stat()
            let found = fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 ? info : nil
            if let found, found.st_mode & S_IFMT == S_IFDIR, entry.kind != .directory {
                result.removedFolders.insert(name)
            }
            switch entry.kind {
            case .directory:
                try writeFolder(entry, fd: fd, found: found)
            case .symlink:
                guard let target = ContainerCopies.copyLinkTarget(entry.linkTarget, at: base + "/" + name) else {
                    if found != nil { try discard(name, in: fd, result: &result) }
                    continue
                }
                if entry.targetIsDirectory, topFD >= 0 {
                    makeFolders(topFD, PathSpelling.normalizedComponents(entry.linkTarget, from: PathSpelling.normalizedComponents(base)))
                }
                try writeLink(target, named: name, in: fd, modified: entry.modified)
            case .file:
                let data = contents[FilePathKey(name)]
                if try writeFile(entry, fd: fd, found: found, data: data),
                   fetchesEagerly(size: entry.size, mode: entry.mode, bytes: eagerBytes, count: result.eager.count) {
                    eagerBytes += entry.size
                    result.eager.append(folder.appending(path: name))
                }
                if data != nil { result.fetched.append(folder.appending(path: name)) }
            case .other:
                continue
            }
            result.visible.append(entry)
        }
        for name in existing.unused.values where !name.hasPrefix(tempPrefix) {
            try discard(name, in: fd, result: &result)
        }
        return result
    }

    private static func discard(_ name: String, in fd: Int32, result: inout Applied) throws {
        var info = stat()
        if fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFDIR {
            result.removedFolders.insert(name)
        }
        try removeFromCopy(name, in: fd)
    }

    private static func removeFromCopy(_ name: String, in fd: Int32) throws {
        removeAt(fd, name)
        var info = stat()
        guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else { throw CocoaError(.fileWriteUnknown) }
    }

    /// A listed folder, made where it isn't one yet (whatever else is there goes), and marked like the files.
    private static func writeFolder(_ entry: ListedEntry, fd: Int32, found: stat?) throws {
        let name = entry.name
        let isFolder = found.map { $0.st_mode & S_IFMT == S_IFDIR } ?? false
        if found != nil, !isFolder { removeAt(fd, name) }
        if !isFolder { mkdirat(fd, name, 0o755) }
        let child = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard child >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { close(child) }
        try markDownloaded(child)
        remember(entry.modified, onFolder: child)
    }

    private static func writeLink(_ target: String, named name: String, in fd: Int32, modified: Date?) throws {
        if linkTarget(name, fd: fd)?.utf8.elementsEqual(target.utf8) == true { return }
        removeAt(fd, name)
        guard symlinkat(target, fd, name) == 0 else { throw CocoaError(.fileWriteUnknown) }
        setLinkTimes(fd, name, modified)
    }

    /// A listed file: written when its contents came with the listing; else a placeholder, made again only when its
    /// size or date changed. Whether a placeholder is left, which may be fetched now.
    private static func writeFile(_ entry: ListedEntry, fd: Int32, found: stat?, data: Data?) throws -> Bool {
        let name = entry.name
        let isFile = found.map { $0.st_mode & S_IFMT == S_IFREG } ?? false
        let same = isFile && found.map {
            Int64($0.st_size) == entry.size && Int($0.st_mtimespec.tv_sec) == ContainerTime.seconds(entry.modified)
        } == true
        let mode = found?.st_mode ?? 0
        let placeholder = same && ContainerCopies.isPlaceholderMode(mode)
        // A placeholder follows the container's execute bits (`chmod +x` changes neither size nor date).
        if placeholder, mode & 0o111 != mode_t(entry.mode & 0o111) {
            fchmodat(fd, name, mode_t(entry.mode & 0o111), AT_SYMLINK_NOFOLLOW)
        }
        if let data {
            if same, !placeholder { return false }
            if found != nil, !isFile { removeAt(fd, name) }
            try write(data, as: name, fd: fd, mode: entry.mode, modified: entry.modified)
            return false
        }
        if !same {
            if found != nil { removeAt(fd, name) }
            try makePlaceholder(name, fd: fd, size: entry.size, mode: entry.mode, modified: entry.modified)
        }
        return !same || placeholder
    }

    /// Streams the container's file at `containerPath` into the placeholder at `url`, replacing it when complete.
    package static func fetchFile(_ engine: ContainerEngine, id: String, containerPath: String, to url: URL, stop: StopFlag) throws {
        let folder = url.deletingLastPathComponent()
        let fd = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
        defer { close(fd) }
        try fetchFile(engine, id: id, containerPath: containerPath, into: fd, name: url.lastPathComponent, stop: stop)
    }

    /// The same, into the folder open at `fd`.
    private static func fetchFile(_ engine: ContainerEngine, id: String, containerPath: String, into fd: Int32, name: String, stop: StopFlag) throws {
        var placeholder = stat()
        let expectedPlaceholder = (fstatat(fd, name, &placeholder, AT_SYMLINK_NOFOLLOW) == 0
            && placeholder.st_mode & S_IFMT == S_IFREG
            && ContainerCopies.isPlaceholderMode(placeholder.st_mode)) ? FileIdentity.from(placeholder) : nil
        let temp = tempPrefix + UUID().uuidString
        var out: Int32 = -1
        var reader = TarReader()
        var entry: TarEntry?
        var done = false
        defer {
            if out >= 0 { close(out) }
            if !done { unlinkat(fd, temp, 0) }
        }
        try ContainerAPI.archive(engine, id: id, path: containerPath, shouldStop: { stop.isSet }) { chunk in
            try reader.feed(chunk) { event in
                switch event {
                case .begin(let first):
                    guard entry == nil else { return }
                    entry = first
                    if first.kind == .file {
                        out = openat(fd, temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                        guard out >= 0 else { throw CocoaError(.fileWriteNoPermission) }
                        try markDownloaded(out)
                    }
                case .data(let data):
                    // Only the first entry's: anything after it in the stream isn't this file.
                    guard out >= 0, !done else { return }
                    try writeAll(data, to: out)
                case .end:
                    done = entry != nil
                }
            }
            return !done
        }
        guard done, let entry, entry.kind == .file, out >= 0 else {
            done = false
            throw ContainerAPIError.notFound
        }
        fchmod(out, mode_t(readable(entry.mode)))
        setTimes(out, entry.modified)
        close(out)
        out = -1
        // Only over the placeholder: if the folder was listed again meanwhile and it's something else now, leave that.
        var info = stat()
        guard let expectedPlaceholder,
              fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFREG,
              ContainerCopies.isPlaceholderMode(info.st_mode), FileIdentity.from(info) == expectedPlaceholder,
              renameat(fd, temp, fd, name) == 0 else {
            done = false
            return
        }
        restoreTimes(fd)
    }

    /// A link's own date (not what it points to).
    private static func setLinkTimes(_ fd: Int32, _ name: String, _ date: Date?) {
        guard let date, let seconds = Optional(date.timeIntervalSince1970), seconds.isFinite, abs(seconds) < 1e11 else { return }
        let spec = timespec(tv_sec: Int(seconds.rounded(.down)), tv_nsec: 0)
        var times = [spec, spec]
        utimensat(fd, name, &times, AT_SYMLINK_NOFOLLOW)
    }

    /// The extended attribute holding a copy folder's date in the container.
    private static let dateAttribute = "dev.strata.modified"

    /// Gives the folder open at `fd` its date in the container, and remembers it for after Strata writes into it.
    package static func remember(_ date: Date?, onFolder fd: Int32) {
        guard let date, ContainerTime.date(date.timeIntervalSince1970) != nil else { return }
        let text = String(date.timeIntervalSince1970)
        _ = text.withCString { fsetxattr(fd, dateAttribute, $0, strlen($0), 0, 0) }
        setTimes(fd, date)
    }

    /// Sets the folder open at `fd` back to its date in the container (if it has one).
    package static func restoreTimes(_ fd: Int32) {
        var buffer = [CChar](repeating: 0, count: 64)
        let count = fgetxattr(fd, dateAttribute, &buffer, 63, 0, 0)
        guard count > 0, let seconds = Double(String(decoding: buffer[0..<count].map { UInt8(bitPattern: $0) }, as: UTF8.self)),
              let date = ContainerTime.date(seconds) else { return }
        setTimes(fd, date)
    }

    /// Makes the folders at `parts` below `fd` (a link's target), stopping at anything that isn't a folder or is a link.
    private static func makeFolders(_ fd: Int32, _ parts: [String]) {
        guard !parts.isEmpty, parts.count <= 64, parts.allSatisfy({ ContainerCopies.isSafeName($0) && !$0.hasPrefix(tempPrefix) }) else { return }
        var current = fd
        defer { if current != fd { close(current) } }
        for part in parts {
            var info = stat()
            if fstatat(current, part, &info, AT_SYMLINK_NOFOLLOW) != 0 {
                guard mkdirat(current, part, 0o755) == 0 else { return }
            } else if info.st_mode & S_IFMT != S_IFDIR {
                return
            }
            let next = openat(current, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if current != fd { close(current) }
            current = fd
            guard next >= 0 else { return }
            try? markDownloaded(next)
            current = next
        }
    }

    /// Writes the container's folder at `containerPath`, with everything in it, into `folder` (its copy), then removes
    /// what the container no longer has.
    package static func writeTree(_ engine: ContainerEngine, id: String, containerPath: String, into folder: URL, stop: StopFlag) throws {
        let rootFD = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard rootFD >= 0 else { throw CocoaError(.fileReadNoPermission) }
        let writer = TreeWriter(rootFD: rootFD, containerPath: containerPath)
        defer { writer.close() }
        try ContainerAPI.archive(engine, id: id, path: containerPath, shouldStop: { stop.isSet }) { chunk in
            try writer.feed(chunk)
        }
        let rootName = try writer.finishedRoot()
        try writer.linkHardlinks(under: rootName, engine, id: id, stop: stop)
        writer.removeWhatsGoneAndDateFolders()
    }

    /// One container folder written into its copy from a tar stream, entry by entry (depth first), then its hard links,
    /// then what the container no longer has removed.
    nonisolated private final class TreeWriter {
        let rootFD: Int32
        let containerPath: String
        let base: String
        private let folded: @Sendable (String) -> String
        /// The folders open along the current entry's path (a tar stream goes depth first).
        private var stack: [(name: String, fd: Int32, previous: PreviousNames)] = []
        private let previous: PreviousNames
        /// Every item written, by its folded path (see `folded`), with its spelling.
        private var seen: [String: String] = [:]
        private var materialized = Set<FilePathKey>()
        private var hardlinks: [(parts: [String], target: String)] = []
        /// Folders' dates in the container, set once everything is written into them.
        private var folderDates: [(parts: [String], date: Date?)] = []
        private var reader = TarReader()
        private var paths = ContainerArchivePaths()
        private var file: (fd: Int32, parent: Int32, temp: String, name: String, entry: TarEntry, path: FilePathKey)?

        init(rootFD: Int32, containerPath: String) {
            self.rootFD = rootFD
            self.containerPath = containerPath
            base = containerPath == "/" ? "" : containerPath
            folded = folding(in: rootFD)
            previous = PreviousNames(in: rootFD, folded: folded)
        }

        /// A file being written is dropped, then every folder open is closed, the copy's own last.
        func close() {
            if let open = file {
                Darwin.close(open.fd)
                unlinkat(open.parent, open.temp, 0)
            }
            closeFolders()
            Darwin.close(rootFD)
        }

        private func closeFolders() {
            stack.forEach { Darwin.close($0.fd) }
            stack.removeAll()
        }

        /// Whether to go on reading.
        func feed(_ chunk: Data) throws -> Bool {
            try reader.feed(chunk) { event in
                switch event {
                case .begin(let entry): try begin(entry)
                case .data(let data): if let open = file { try writeAll(data, to: open.fd) }
                case .end: try endFile()
                }
            }
            return !reader.isFinished
        }

        private func prepareParent(for child: String) throws -> Int32 {
            let fd = stack.last?.fd ?? rootFD
            let names = stack.last?.previous ?? previous
            if let old = names.replaced(by: child, key: folded(child)) {
                try removeFromCopy(old, in: fd)
            }
            return fd
        }

        /// The folder for `parts` (made if needed, never through a link), with the stack kept to that path.
        private func folderFD(_ parts: ArraySlice<String>) throws -> Int32 {
            var common = 0
            while common < stack.count, common < parts.count, stack[common].name == parts[parts.startIndex + common] { common += 1 }
            while stack.count > common { Darwin.close(stack.removeLast().fd) }
            for part in parts.dropFirst(common) {
                let parent = try prepareParent(for: part)
                var info = stat()
                if fstatat(parent, part, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT != S_IFDIR {
                    removeAt(parent, part)
                }
                mkdirat(parent, part, 0o755)
                let fd = openat(parent, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
                stack.append((part, fd, PreviousNames(in: fd, folded: folded)))
                try markDownloaded(fd)
            }
            return stack.last?.fd ?? rootFD
        }

        /// An entry's path below the folder copied, as safe names, while it's the first spelling of each name on it
        /// the copy's disk can tell apart; nil for one to skip. The stream's first entry is that folder itself.
        private func place(of entry: TarEntry) throws -> (parts: [String], path: String, key: String)? {
            guard let rest = try paths.path(of: entry)?.relative else { return nil }
            let parts = rest.unicodeScalars.split(separator: "/").map(String.init)
            guard !parts.isEmpty, entry.kind != .other,
                  parts.allSatisfy({ ContainerCopies.isSafeName($0) && !$0.hasPrefix(tempPrefix) }) else { return nil }
            // Two names the copy's disk can't tell apart: the first one wins.
            var path = "", key = ""
            for (index, part) in parts.enumerated() {
                let separator = index == 0 ? "" : "/"
                path += separator + part
                key += separator + folded(part)
                if let spelling = seen[key], !spelling.utf8.elementsEqual(path.utf8) { return nil }
                if index + 1 < parts.count { seen[key] = path }
            }
            return (parts, path, key)
        }

        private func begin(_ entry: TarEntry) throws {
            guard let (parts, path, key) = try place(of: entry), let last = parts.last else { return }
            _ = try folderFD(parts.dropLast()[...])
            let parent = try prepareParent(for: last)
            switch entry.kind {
            case .directory:
                seen[key] = path
                _ = try folderFD(parts[...])
                folderDates.append((parts, entry.modified))
            case .symlink:
                guard let target = ContainerCopies.copyLinkTarget(entry.linkTarget, at: base + "/" + path) else { return }
                seen[key] = path
                try writeLink(target, named: last, in: parent, modified: entry.modified)
            case .hardlink:
                // Linked to its first name once the stream is through (hardlinks carry no data).
                seen[key] = path
                hardlinks.append((parts, entry.linkTarget))
            case .file:
                seen[key] = path
                try beginFile(entry, named: last, in: parent, path: FilePathKey(path))
            case .other:
                return
            }
        }

        /// Opens a temporary file next to the entry's place, unless the same file is already there.
        private func beginFile(_ entry: TarEntry, named last: String, in parent: Int32, path: FilePathKey) throws {
            var info = stat()
            if fstatat(parent, last, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFREG, !ContainerCopies.isPlaceholderMode(info.st_mode),
               Int64(info.st_size) == entry.size, Int(info.st_mtimespec.tv_sec) == ContainerTime.seconds(entry.modified) {
                materialized.insert(path)
                return  // Already here.
            }
            let temp = tempPrefix + UUID().uuidString
            let out = openat(parent, temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard out >= 0 else { throw CocoaError(.fileWriteNoPermission) }
            file = (out, parent, temp, last, entry, path)
            try markDownloaded(out)
        }

        /// The file written whole takes its place (a folder there goes); one that can't keeps nothing behind.
        private func endFile() throws {
            guard let open = file else { return }
            file = nil
            fchmod(open.fd, mode_t(readable(open.entry.mode)))
            setTimes(open.fd, open.entry.modified)
            Darwin.close(open.fd)
            var info = stat()
            if fstatat(open.parent, open.name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFDIR {
                removeAt(open.parent, open.name)
            }
            try install(open.temp, as: open.name, in: open.parent)
            materialized.insert(open.path)
        }

        /// The folder copied, once the stream has gone through: one cut short says nothing about what's gone.
        func finishedRoot() throws -> String {
            let rootName = try paths.finishedRoot(in: reader)
            closeFolders()
            return rootName
        }

        func linkHardlinks(under rootName: String, _ engine: ContainerEngine, id: String, stop: StopFlag) throws {
            for link in hardlinks {
                try linkHardlink(link, under: rootName, engine, id: id, stop: stop)
            }
            closeFolders()
        }

        /// A hard link to its first name when that's a file this copy has whole; otherwise fetched on its own.
        private func linkHardlink(_ link: (parts: [String], target: String), under rootName: String,
                                  _ engine: ContainerEngine, id: String, stop: StopFlag) throws {
            // Absolute targets refer to the container root, not the basename of this copied subfolder.
            let target = containerPath == "/" ? ContainerArchivePaths.name(link.target) : link.target
            let absolute = target.unicodeScalars.first == "/"
            let targetRest = absolute ? nil : ContainerArchivePaths.relative(target, to: rootName)
            guard absolute || targetRest != nil else { return }
            let targetParts = targetRest?.unicodeScalars.split(separator: "/").map(String.init) ?? []
            if targetRest != nil {
                guard !targetParts.isEmpty, targetParts.allSatisfy({ ContainerCopies.isSafeName($0) && !$0.hasPrefix(tempPrefix) }) else { return }
            }
            let currentTarget = !targetParts.isEmpty
                && materialized.contains(FilePathKey(targetParts.joined(separator: "/")))
            let linkDir = try folderFD(link.parts.dropLast()[...])
            let name = link.parts[link.parts.count - 1]
            var linked = false
            if currentTarget, let targetDir = openPath(rootFD, targetParts.dropLast()[...]) {
                var targetInfo = stat()
                let targetName = targetParts[targetParts.count - 1]
                if fstatat(targetDir, targetName, &targetInfo, AT_SYMLINK_NOFOLLOW) == 0,
                   targetInfo.st_mode & S_IFMT == S_IFREG, !ContainerCopies.isPlaceholderMode(targetInfo.st_mode) {
                    removeAt(linkDir, name)
                    linked = linkat(targetDir, targetName, linkDir, name, 0) == 0
                }
                if targetDir != rootFD { Darwin.close(targetDir) }
            }
            if !linked {
                // Its first name is outside this folder: fetch it on its own.
                removeAt(linkDir, name)
                let path = base + "/" + link.parts.joined(separator: "/")
                try makePlaceholder(name, fd: linkDir, size: 0, mode: 0, modified: nil)
                try fetchFile(engine, id: id, containerPath: path, into: linkDir, name: name, stop: stop)
            }
            materialized.insert(FilePathKey(link.parts.joined(separator: "/")))
        }

        func removeWhatsGoneAndDateFolders() {
            sweep(rootFD, prefix: "", keeping: seen, folded: folded)
            for folder in folderDates.reversed() {
                guard let fd = openPath(rootFD, folder.parts[...]) else { continue }
                remember(folder.date, onFolder: fd)
                if fd != rootFD { Darwin.close(fd) }
            }
            restoreTimes(rootFD)
        }
    }

    /// Removes what's in the folder open at `fd` but not in `keeping` (folded paths), recursively and without following
    /// links.
    private static func sweep(_ fd: Int32, prefix: String, keeping: [String: String], folded: (String) -> String) {
        for name in DirectoryEntryName.names(inFolder: fd) where !name.hasPrefix(tempPrefix) {
            let key = prefix + folded(name)
            guard keeping[key] != nil else {
                removeAt(fd, name)
                continue
            }
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFDIR else { continue }
            let child = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard child >= 0 else { continue }
            sweep(child, prefix: key + "/", keeping: keeping, folded: folded)
            close(child)
        }
    }

    /// The folder at `parts` below `fd`, opened without following links (nil if any part isn't a folder).
    private static func openPath(_ fd: Int32, _ parts: ArraySlice<String>) -> Int32? {
        var current = fd
        for part in parts {
            let next = openat(current, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if current != fd { close(current) }
            guard next >= 0 else { return nil }
            current = next
        }
        return current
    }

    private static func write(_ data: Data, as name: String, fd: Int32, mode: UInt32, modified: Date?) throws {
        let temp = tempPrefix + UUID().uuidString
        let out = openat(fd, temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard out >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        do {
            try markDownloaded(out)
            try writeAll(data, to: out)
        } catch {
            close(out)
            unlinkat(fd, temp, 0)
            throw error
        }
        fchmod(out, mode_t(readable(mode)))
        setTimes(out, modified)
        close(out)
        try install(temp, as: name, in: fd)
    }

    private static func install(_ temp: String, as name: String, in fd: Int32) throws {
        if renameat(fd, temp, fd, name) != 0 {
            unlinkat(fd, temp, 0)
            throw CocoaError(.fileWriteUnknown)
        }
    }

    private static func makePlaceholder(_ name: String, fd: Int32, size: Int64, mode: UInt32, modified: Date?) throws {
        let out = openat(fd, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard out >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { close(out) }
        // Sparse: the right size, without taking the space.
        ftruncate(out, off_t(max(size, 0)))
        setTimes(out, modified)
        // Unreadable until fetched; a program keeps its execute bits, so it shows as one (its kind and icon).
        fchmod(out, mode_t(mode & 0o111))
    }

    /// Fetched files are readable by you whatever the container said, and read-only (an edit saved into a copy would
    /// be lost at the next listing); no set-ID bits.
    package static func readable(_ mode: UInt32) -> UInt32 { (mode & 0o555) | 0o400 }

    private static let downloadAgent = "Strata Files"

    /// A container's or a server's files come from another machine, so they're marked as downloaded: Gatekeeper checks
    /// an app, script or `.command` from one before it runs, and copies keep the mark, as Finder's do. The mark is the one
    /// macOS itself gives a download made by Strata Files, with the macOS 26 format as a fallback.
    package static let quarantine: [UInt8] = systemQuarantine()
        ?? Array("0281;\(String(Int(Date().timeIntervalSince1970), radix: 16));\(downloadAgent);\(UUID().uuidString)".utf8)

    /// The mark macOS writes for a download by this app, read back from a scratch file. Nil unless it's one that says
    /// "downloaded" and not "already approved".
    package static func systemQuarantine() -> [UInt8]? {
        let probe = FileManager.default.temporaryDirectory.appending(path: "strata-quarantine-\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: probe.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { return nil }
        defer { unlink(probe.path) }
        var values = URLResourceValues()
        values.quarantineProperties = [kLSQuarantineAgentNameKey as String: downloadAgent,
                                       kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload as String]
        var url = probe
        guard (try? url.setResourceValues(values)) != nil else { return nil }
        let size = getxattr(probe.path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW)
        guard size > 5, size < 512 else { return nil }
        var mark = [UInt8](repeating: 0, count: size)
        guard getxattr(probe.path, "com.apple.quarantine", &mark, size, 0, XATTR_NOFOLLOW) == size,
              mark[4] == UInt8(ascii: ";"), let flags = UInt32(String(decoding: mark[0..<4], as: UTF8.self), radix: 16),
              flags & 0x0001 != 0, flags & 0x0040 == 0 else { return nil }
        // Flags; time; the app that downloaded it; the download's ID. The app is named when macOS left it out.
        var fields = String(decoding: mark, as: UTF8.self).split(separator: ";", omittingEmptySubsequences: false).map(String.init)
        guard fields.count >= 4 else { return nil }
        if fields[2].isEmpty { fields[2] = downloadAgent }
        return Array(fields.joined(separator: ";").utf8)
    }

    /// Marks the file or folder open at `fd` as downloaded (see `quarantine`). Throws when it can't be, so nothing
    /// unmarked is placed; disks that can't keep the mark at all are the exception.
    package static func markDownloaded(_ fd: Int32) throws {
        guard fsetxattr(fd, "com.apple.quarantine", quarantine, quarantine.count, 0, 0) != 0, errno != ENOTSUP else { return }
        throw CocoaError(.fileWriteNoPermission)
    }

    private static func setTimes(_ fd: Int32, _ date: Date?) {
        guard let date, let seconds = Optional(date.timeIntervalSince1970), seconds.isFinite, abs(seconds) < 1e11 else { return }
        let whole = seconds.rounded(.down)
        let spec = timespec(tv_sec: Int(whole), tv_nsec: min(999_999_999, max(0, Int((seconds - whole) * 1e9))))
        var times = [spec, spec]
        futimens(fd, &times)
    }

    private static func writeAll(_ data: Data, to fd: Int32) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let written = Darwin.write(fd, base + offset, raw.count - offset)
                if written < 0, errno == EINTR { continue }
                guard written > 0 else { throw CocoaError(.fileWriteOutOfSpace) }
                offset += written
            }
        }
    }

    private static func linkTarget(_ name: String, fd: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: 4097)
        let count = readlinkat(fd, name, &buffer, 4096)
        guard count >= 0 else { return nil }
        return String(decoding: buffer[0..<count].map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// Removes an item of the folder open at `fd` (a folder with all it holds), never following a link.
    package static func removeAt(_ fd: Int32, _ name: String) {
        var info = stat()
        guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return }
        if info.st_mode & S_IFMT == S_IFDIR {
            fchmodat(fd, name, 0o755, 0)
            let child = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if child >= 0 {
                for item in DirectoryEntryName.names(inFolder: child) { removeAt(child, item) }
                close(child)
            }
            unlinkat(fd, name, AT_REMOVEDIR)
        } else {
            unlinkat(fd, name, 0)
        }
    }
}
