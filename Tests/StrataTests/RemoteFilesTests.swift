import Foundation
import Synchronization
import Testing
@testable import Strata
@testable import StrataAI
@testable import StrataConnections
@testable import StrataDev
@testable import StrataFiles
@testable import StrataQueue
@testable import StrataModel
@testable import StrataSearch

/// A server's copy, end to end, against macOS's own `sftp-server` over a pipe (no network, no login): listing into the
/// copy, fetching, and changes made on the "server" (a temporary folder) and shown in the copy.
struct RemoteFilesTests {
    let sandbox: TestTree
    let server: URL
    let remote: RemoteServer
    /// The copies' folder, and which server each copy there is of: the suite's own.
    let cache: TestTree
    let copies: RemoteCopyStore
    let files: RemoteFiles
    let client: SFTPClient
    let folder: URL

    init() throws {
        let fm = FileManager.default
        let sandbox = try TestTree("server/")
        self.sandbox = sandbox
        server = sandbox.url("server")
        try fm.createDirectory(at: server.appending(path: "docs"), withIntermediateDirectories: true)
        try fm.createDirectory(at: server.appending(path: "sub/deep"), withIntermediateDirectories: true)
        try Data("hello".utf8).write(to: server.appending(path: "note.txt"))
        try Data("inside".utf8).write(to: server.appending(path: "docs/inside.txt"))
        try Data("deep".utf8).write(to: server.appending(path: "sub/deep/file.txt"))
        try Data(repeating: 7, count: 2_000_000).write(to: server.appending(path: "big.bin"))
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_600_000_000)], ofItemAtPath: server.appending(path: "big.bin").path)
        try fm.createSymbolicLink(atPath: server.appending(path: "shortcut").path, withDestinationPath: "docs")

        let remote = RemoteServer(id: UUID().uuidString, kind: .sftp, name: "Test", host: "localhost")
        self.remote = remote
        cache = try TestTree()
        copies = RemoteCopyStore(root: cache.url("Servers"), server: { $0 == remote.id ? remote : nil })
        let sftp = try SFTPClient(executable: URL(fileURLWithPath: "/usr/libexec/sftp-server"), arguments: ["-d", server.path])
        client = sftp
        let backend = SFTPBackend(client: sftp)
        files = RemoteFiles(copies: copies, backends: { _ in backend })
        // The server's folder, as it is in the copy (the "server" is this Mac: its `/` is the copy's top).
        folder = RemoteCopies.url(forRemotePath: server.path, top: copies.top(of: remote.id))
    }

    func cleanUp() {
        client.close()
        copies.remove(remote.id)
        try? FileManager.default.removeItem(at: server)
    }

    func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<100 where !condition() { try? await Task.sleep(for: .milliseconds(50)) }
    }

    @Test func theProviderInterfaceUsesItsInjectedServerAndPreservesFetchedFiles() async throws {
        defer { cleanUp() }
        let original = sandbox.snapshot()
        let providers = CopyProviders(servers: files, containers: ContainerFiles(copies: ContainerCopyStore(root: cache.url("Containers"))))
        await providers.refresh(folder)
        let big = folder.appending(path: "big.bin")
        #expect(providers.contains(big) && providers.isPlaceholder(big))
        #expect(providers.sourceName(big) == remote.name)
        #expect(providers.displayPath(big) == "localhost:" + server.appending(path: "big.bin").path)
        try await providers.fetch([big])
        #expect(!providers.isPlaceholder(big))
        #expect(try Data(contentsOf: big) == Data(repeating: 7, count: 2_000_000))
        let attributes = try FileManager.default.attributesOfItem(atPath: big.path)
        #expect((attributes[.posixPermissions] as? NSNumber).map { $0.intValue & 0o222 } == 0)
        #expect(getxattr(big.path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW) > 0)
        // Relisting leaves already-fetched contents intact; ordinary local paths never reach the provider.
        await providers.invalidate(folder)
        await providers.refresh(folder)
        try await providers.prepareForCopying([big, server.appending(path: "big.bin")])
        #expect(try Data(contentsOf: big) == Data(contentsOf: server.appending(path: "big.bin")))
        #expect(sandbox.snapshot() == original)
    }

    @Test func unresponsiveListingsRetireOnlyTheirOwningPoolAndLeaveOtherErrorsConnected() async throws {
        defer { cleanUp() }
        let original = sandbox.snapshot()
        let errors: [any Error] = [SFTPError.stoppedAnswering, SFTPError.status(SFTPError.permissionDenied, "Fixture"),
                                  SFTPError.stopped, CancellationError()]
        for (index, error) in errors.enumerated() {
            let backend = HeldListingBackend(next: []), other = HeldListingBackend(next: []), retired = Counter()
            let definition = remote
            let sessions = RemoteSessions(server: { $0 == definition.id ? definition : nil },
                connect: { _ in backend }, changed: { _, connected in if !connected { retired.add(1) } })
            let unrelated = RemoteSessions(server: { $0 == definition.id ? definition : nil },
                connect: { _ in other }, changed: { _, _ in })
            _ = try await unrelated.backend(for: definition.id)
            let files = RemoteFiles(sessions: sessions, copies: copies)
            let before = TestTree.listing(of: folder)
            let reading = Task { await files.refresh(folder) }
            await backend.waitUntilStarted()
            await backend.failFirst(error)
            await reading.value
            #expect(backend.closes.value == (index == 0 ? 1 : 0))
            #expect(retired.value == (index == 0 ? 1 : 0))
            #expect(await sessions.isConnected(definition.id) == (index != 0))
            #expect(other.closes.value == 0)
            #expect(try await unrelated.backend(for: definition.id) === other)
            #expect(TestTree.listing(of: folder) == before)
            await sessions.disconnect(definition.id)
            await unrelated.disconnect(definition.id)
        }
        #expect(sandbox.snapshot() == original)
    }

    @Test func failedBackendAcquisitionHasNoConnectionToRetire() async throws {
        defer { cleanUp() }
        let original = sandbox.snapshot(), before = TestTree.listing(of: folder), retired = Counter()
        let files = RemoteFiles(copies: copies, backends: { _ in throw SFTPError.stoppedAnswering }, retire: { _, _ in retired.add(1) })
        await files.refresh(folder)
        #expect(retired.value == 0)
        #expect(TestTree.listing(of: folder) == before)
        #expect(sandbox.snapshot() == original)
    }

    @Test func lateListingTimeoutCannotRetireAReplacementOrRevokeItsReservation() async throws {
        defer { cleanUp() }
        let original = sandbox.snapshot()
        for installBeforeFailure in [false, true] {
            let previous = HeldListingBackend(next: []), replacement = HeldListingBackend(next: [])
            let definition = remote
            let sessions = RemoteSessions(server: { $0 == definition.id ? definition : nil },
                connect: { _ in previous }, changed: { _, _ in })
            let files = RemoteFiles(sessions: sessions, copies: copies)
            let before = TestTree.listing(of: folder)
            let reading = Task { await files.refresh(folder) }
            await previous.waitUntilStarted()
            let reservation = try await sessions.reserveReplacement(for: definition.id)
            if installBeforeFailure { #expect(try await sessions.install(replacement, replacing: reservation, save: {})) }
            await previous.failFirst(SFTPError.stoppedAnswering)
            await reading.value
            #expect(previous.closes.value == 1 && replacement.closes.value == 0)
            if !installBeforeFailure {
                #expect(reservation.isValid)
                #expect(try await sessions.install(replacement, replacing: reservation, save: {}))
            }
            #expect(try await sessions.backend(for: definition.id) === replacement)
            #expect(TestTree.listing(of: folder) == before)
            await sessions.disconnect(definition.id)
            #expect(replacement.closes.value == 1)
        }
        #expect(sandbox.snapshot() == original)
    }

    @Test func invalidatingAnInFlightListingReadsAgainBeforeReportingItFresh() async throws {
        defer { cleanUp() }
        let original = sandbox.snapshot()
        let before = ListedEntry(name: "before.txt", kind: .file, size: 10, mode: 0o600, modified: nil, linkTarget: "")
        let after = ListedEntry(name: "after.txt", kind: .file, size: 20, mode: 0o600, modified: nil, linkTarget: "")
        let backend = HeldListingBackend(next: [after])
        defer { Task { await backend.finishFirst([]) } }
        let clock = TestClock()
        let files = RemoteFiles(copies: copies, now: clock.now, backends: { _ in backend })
        let reading = Task { await files.refresh(folder) }
        await backend.waitUntilStarted()
        await files.invalidate(folder)
        clock.advance(by: RemoteFiles.freshFor * 2)
        await backend.finishFirst([before])
        await reading.value
        #expect(await backend.calls == 2)
        #expect(TestTree.listing(of: folder) == ["after.txt"])
        // Freshness begins when the replacement read finishes, regardless of how long the first read took.
        clock.advance(by: RemoteFiles.freshFor - 1)
        await files.refresh(folder)
        #expect(await backend.calls == 2)
        clock.advance(by: 1)
        await files.refresh(folder)
        #expect(await backend.calls == 3)
        clock.advance(by: RemoteFiles.freshFor)
        await files.refresh(folder)
        #expect(await backend.calls == 4)
        await files.discard(remote.id)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        await files.refresh(folder)
        #expect(await backend.calls == 5)
        #expect(TestTree.listing(of: folder) == ["after.txt"])
        #expect(sandbox.snapshot() == original)
    }

    @Test func discardingACopyDrainsItsListingBeforeRemovingIt() async throws {
        defer { cleanUp() }
        let original = sandbox.snapshot()
        let copies = self.copies
        let top = try copies.prepare(remote)
        let item = ListedEntry(name: "late.txt", kind: .file, size: 10, mode: 0o600, modified: nil, linkTarget: "")
        let backend = HeldListingBackend(next: [item])
        defer { Task { await backend.finishFirst([]) } }
        let files = RemoteFiles(copies: copies, backends: { _ in backend }, removeCopy: { id in
            #expect(backend.completions.value == 1)
            copies.remove(id)
        })
        let reading = Task { await files.refresh(folder) }
        await backend.waitUntilStarted()
        await files.invalidate(folder)
        let removing = await Self.beginDiscard(files, id: remote.id)
        #expect(await Self.discardStillWaiting(files, id: remote.id))
        #expect(FileManager.default.fileExists(atPath: top.path))
        await backend.finishFirst([item])
        await reading.value
        await removing.value
        #expect(await backend.calls == 1)
        #expect(!FileManager.default.fileExists(atPath: top.path))
        #expect(sandbox.snapshot() == original)
    }

    @Test func disconnectWaitsForAnActiveDownloadToStopBeforeRemovingItsCopy() async throws {
        defer { cleanUp() }
        let original = sandbox.snapshot()
        let backend = HeldDownloadBackend()
        defer { Task { await backend.finish() } }
        let removals = Counter()
        let files = RemoteFiles(copies: copies, backends: { _ in backend }, removeCopy: { id in
            removals.add(1)
            copies.remove(id)
        })
        await files.refresh(folder)
        let item = folder.appending(path: "held.txt")
        let fetching = Task { try await files.fetch([item]) }
        await backend.waitUntilStarted()
        var removed = false
        let removing = Task { await files.discard(remote.id); removed = true }
        while !(await files.closing.contains(remote.id)) && !removed { await Task.yield() }
        #expect(!removed)
        let secondRemoval = await Self.beginDiscard(files, id: remote.id)
        await backend.finish()
        let result = await fetching.result
        if case .success = result { Issue.record("The disconnected download should stop") }
        await removing.value
        await secondRemoval.value
        #expect(removals.value == 1)
        #expect(!FileManager.default.fileExists(atPath: copies.top(of: remote.id).path))
        await files.refresh(folder)
        try await files.fetch([item])
        #expect(await backend.downloads == 2)
        #expect(try Data(contentsOf: item) == Data("data".utf8))
        #expect(sandbox.snapshot() == original)
    }

    @Test func cancellingOneServerReaderKeepsAnotherReadersDownloadAlive() async throws {
        defer { cleanUp() }
        let original = sandbox.snapshot()
        let backend = HeldDownloadBackend()
        defer { Task { await backend.finish() } }
        let files = RemoteFiles(copies: copies, backends: { _ in backend })
        await files.refresh(folder)
        let item = folder.appending(path: "held.txt")
        let first = Task { try await files.fetch([item]) }
        await backend.waitUntilStarted()
        var secondEnded = false
        let second = Task { defer { secondEnded = true }; try await files.fetch([item]) }
        let key = item.standardizedFileURL.path
        while await files.fetches.waiterCount(for: key) < 2 && !secondEnded { await Task.yield() }
        #expect(!secondEnded)
        #expect(await files.fetches.waiterCount(for: key) == 2)
        first.cancel()
        while await files.fetches.waiterCount(for: key) == 2 { await Task.yield() }
        #expect(await files.fetches.waiterCount(for: key) == 1)
        await backend.finish()
        try await first.value
        try await second.value
        #expect(await backend.downloads == 1)
        #expect(try Data(contentsOf: item) == Data("data".utf8))
        #expect(await files.fetches.tasks(under: key).isEmpty)
        #expect(sandbox.snapshot() == original)
    }

    @Test func disconnectAlsoDrainsAutomaticallyPrefetchedFiles() async throws {
        defer { cleanUp() }
        let original = sandbox.snapshot()
        let backend = HeldDownloadBackend(mode: 0o644)
        defer { Task { await backend.finish() } }
        let files = RemoteFiles(copies: copies, backends: { _ in backend }, removeCopy: { id in
            #expect(backend.completions.value == 1)
            copies.remove(id)
        })
        await files.refresh(folder)
        // No explicit fetch: the listing's world-readable file starts a background download.
        await backend.waitUntilStarted()
        let removing = await Self.beginDiscard(files, id: remote.id)
        await backend.finish()
        await removing.value
        #expect(await backend.downloads == 1)
        #expect(backend.completions.value == 1)
        #expect(!FileManager.default.fileExists(atPath: copies.top(of: remote.id).path))
        #expect(await files.fetches.tasks(under: folder.standardizedFileURL.path).isEmpty)
        #expect(sandbox.snapshot() == original)
    }

    private static func discardStillWaiting(_ files: isolated RemoteFiles, id: String) async -> Bool {
        // Only a broken drain can finish while the read is held. Poll on the removal's actor so its
        // queued task can start before we release the read, even when the main actor is busy.
        for _ in 0..<100 {
            guard files.closing.contains(id) else { return false }
            await Task.yield()
        }
        return files.closing.contains(id)
    }

    private static func beginDiscard(_ files: isolated RemoteFiles, id: String) -> Task<Void, Never> {
        // Begin on this actor through the first suspension, while the test still holds the read.
        Task.immediate {
            _ = files.closing
            await files.discard(id)
            #expect(!files.closing.contains(id))
        }
    }

    @Test func listsIntoTheCopy() async throws {
        defer { cleanUp() }
        await files.refresh(folder)
        let names = Set(try FileManager.default.contentsOfDirectory(atPath: folder.path))
        #expect(names == ["docs", "sub", "note.txt", "big.bin", "shortcut"])
        // Not fetched yet: the right size and date, unreadable.
        let big = folder.appending(path: "big.bin")
        #expect(copies.isPlaceholder(big))
        let values = try big.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        #expect(values.fileSize == 2_000_000)
        #expect(values.contentModificationDate == Date(timeIntervalSince1970: 1_600_000_000))
        // A link stays inside the copy.
        #expect(folder.appending(path: "shortcut").resolvingSymlinksInPath().path == folder.appending(path: "docs").resolvingSymlinksInPath().path)
        // Small files come with the listing.
        await waitUntil { !copies.isPlaceholder(folder.appending(path: "note.txt")) }
        #expect(try String(contentsOf: folder.appending(path: "note.txt"), encoding: .utf8) == "hello")
    }

    @Test func fetchesReadOnlyAndMarkedAsDownloaded() async throws {
        defer { cleanUp() }
        await files.refresh(folder)
        let big = folder.appending(path: "big.bin")
        try await files.fetch([big])
        #expect(!copies.isPlaceholder(big))
        #expect(try Data(contentsOf: big) == Data(repeating: 7, count: 2_000_000))
        let attributes = try FileManager.default.attributesOfItem(atPath: big.path)
        #expect((attributes[.posixPermissions] as? NSNumber).map { $0.intValue & 0o222 } == 0)
        #expect(attributes[.modificationDate] as? Date == Date(timeIntervalSince1970: 1_600_000_000))
        #expect(getxattr(big.path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW) > 0)
    }

    @Test func changesHappenOnTheServerThenShow() async throws {
        defer { cleanUp() }
        await files.refresh(folder)
        let made = try await files.makeFolder(named: "New Folder", in: folder)
        #expect(FileManager.default.fileExists(atPath: server.appending(path: "New Folder").path))
        #expect(FileManager.default.fileExists(atPath: made.path))
        await #expect(throws: RemoteError.exists("New Folder")) { _ = try await files.makeFolder(named: "New Folder", in: folder) }

        let renamed = try await files.rename(folder.appending(path: "docs"), to: "Documents")
        #expect(FileManager.default.fileExists(atPath: server.appending(path: "Documents/inside.txt").path))
        #expect(!FileManager.default.fileExists(atPath: server.appending(path: "docs").path))
        #expect(renamed.lastPathComponent == "Documents")
        #expect(FileManager.default.fileExists(atPath: folder.appending(path: "Documents").path))
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "docs").path))
        // Never over something that's there.
        await #expect(throws: RemoteError.exists("note.txt")) { _ = try await files.rename(folder.appending(path: "big.bin"), to: "note.txt") }

        try await files.delete([folder.appending(path: "Documents"), folder.appending(path: "big.bin")])
        #expect(!FileManager.default.fileExists(atPath: server.appending(path: "Documents").path))
        #expect(!FileManager.default.fileExists(atPath: server.appending(path: "big.bin").path))
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "Documents").path))
    }

    @Test func newFilesAreMadeOnTheServerNeverOverAnything() async throws {
        defer { cleanUp() }
        await files.refresh(folder)
        let made = try await files.makeFile(named: "untitled.txt", in: folder)
        #expect(made.lastPathComponent == "untitled.txt")
        #expect(try Data(contentsOf: server.appending(path: "untitled.txt")).isEmpty)
        #expect(FileManager.default.fileExists(atPath: made.path))
        // Nothing left behind under a temporary name.
        #expect(try FileManager.default.contentsOfDirectory(atPath: server.path).filter { $0.hasPrefix(".") }.isEmpty)
        await #expect(throws: RemoteError.exists("note.txt")) { _ = try await files.makeFile(named: "note.txt", in: folder) }
        #expect(try String(contentsOf: server.appending(path: "note.txt"), encoding: .utf8) == "hello")
    }

    @Test func uploadsFilesAndFolders() async throws {
        defer { cleanUp() }
        await files.refresh(folder)
        let local = FileManager.default.temporaryDirectory.appending(path: "strata-upload-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: local) }
        try FileManager.default.createDirectory(at: local.appending(path: "Project/src"), withIntermediateDirectories: true)
        try Data("main".utf8).write(to: local.appending(path: "Project/src/main.swift"))
        try Data("readme".utf8).write(to: local.appending(path: "README.md"))
        try Data("skip".utf8).write(to: local.appending(path: "note.txt"))
        try FileManager.default.createSymbolicLink(atPath: local.appending(path: "Project/escape").path, withDestinationPath: "/etc")

        let sent = Counter()
        let placed = try await files.upload([local.appending(path: "Project"), local.appending(path: "README.md"), local.appending(path: "note.txt")],
                                            into: folder, skipping: ["note.txt"], stop: StopFlag()) { bytes in sent.add(0); _ = bytes }
        #expect(placed.map(\.lastPathComponent) == ["Project", "README.md"])
        #expect(try String(contentsOf: server.appending(path: "Project/src/main.swift"), encoding: .utf8) == "main")
        #expect(try String(contentsOf: server.appending(path: "README.md"), encoding: .utf8) == "readme")
        // A skipped name keeps the server's file; links aren't uploaded.
        #expect(try String(contentsOf: server.appending(path: "note.txt"), encoding: .utf8) == "hello")
        #expect(!FileManager.default.fileExists(atPath: server.appending(path: "Project/escape").path))
        #expect(FileManager.default.fileExists(atPath: folder.appending(path: "README.md").path))
    }

    @Test func preparesAWholeFolderForCopyingOut() async throws {
        defer { cleanUp() }
        await files.refresh(folder)
        try await files.prepareForCopying([folder.appending(path: "sub")])
        let file = folder.appending(path: "sub/deep/file.txt")
        #expect(!copies.isPlaceholder(file))
        #expect(try String(contentsOf: file, encoding: .utf8) == "deep")
    }

    @Test func linksOnTheServerStayInsideTheCopy() async throws {
        defer { cleanUp() }
        let fm = FileManager.default
        try fm.createSymbolicLink(atPath: server.appending(path: "to-etc").path, withDestinationPath: "/etc")
        try fm.createSymbolicLink(atPath: server.appending(path: "way-up").path, withDestinationPath: "../../../../../../../../..")
        try Data("odd".utf8).write(to: server.appending(path: "new\nline \\ name.txt"))
        await files.refresh(folder)
        let top = copies.top(of: remote.id).resolvingSymlinksInPath().path
        for name in ["to-etc", "way-up"] {
            let resolved = folder.appending(path: name).resolvingSymlinksInPath().path
            #expect(resolved == top || resolved.hasPrefix(top + "/"), "\(name) → \(resolved)")
        }
        #expect(FileManager.default.fileExists(atPath: folder.appending(path: "new\nline \\ name.txt").path))
    }

    @Test func stoppingAnSFTPDeleteLeavesTheTreeAndConnectionIntact() async throws {
        defer { cleanUp() }
        let backend = SFTPBackend(client: client)
        let progress = RemoteChangeProgress()
        let before = TestTree.listing(of: server)
        let folder = server.appending(path: "docs").path
        progress.stop()
        await #expect(throws: CancellationError.self) {
            try await backend.remove(folder, progress: progress)
        }
        #expect(progress.snapshot.confirmed == 0)
        #expect(TestTree.listing(of: server) == before)
        #expect(try client.lstat(folder).isDirectory)
    }

    @Test func deletingALinkLeavesWhatItPointsTo() async throws {
        defer { cleanUp() }
        let outside = FileManager.default.temporaryDirectory.appending(path: "strata-outside-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: outside) }
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: outside.appending(path: "precious.txt"))
        try FileManager.default.createSymbolicLink(atPath: server.appending(path: "alias").path, withDestinationPath: outside.path)
        await files.refresh(folder)
        try await files.delete([folder.appending(path: "alias")])
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: server.appending(path: "alias").path)) == nil)
        #expect(FileManager.default.fileExists(atPath: outside.appending(path: "precious.txt").path))
        // A folder holding a link to a folder: the folder goes, the linked one stays.
        try FileManager.default.createDirectory(at: server.appending(path: "holder"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: server.appending(path: "holder/inner").path, withDestinationPath: outside.path)
        await files.refresh(folder)
        let progress = RemoteChangeProgress()
        try await files.delete([folder.appending(path: "holder")], progress: progress)
        #expect(progress.snapshot.confirmed == 2 && progress.snapshot.total == nil)
        #expect(!FileManager.default.fileExists(atPath: server.appending(path: "holder").path))
        #expect(FileManager.default.fileExists(atPath: outside.appending(path: "precious.txt").path))
    }

    @Test func anExclusiveUploadOnlyCleansUpItsOwnUnfinishedFile() throws {
        defer { cleanUp() }
        let local = try TestTree("payload")
        let original = sandbox.snapshot()
        #expect(throws: (any Error).self) {
            try client.upload(local.url("payload"), to: server.appending(path: "note.txt").path, exclusive: true)
        }
        #expect(throws: (any Error).self) {
            try client.upload(local.url("payload"), to: server.appending(path: "staged").path, exclusive: true, stop: { true })
        }
        #expect(sandbox.snapshot() == original)
    }

    @Test func anUnapprovedUploadCannotReplaceAnArrivalOrMergeIntoIt() async throws {
        defer { cleanUp() }
        let local = try TestTree("late.txt", "late/inside")
        let before = try await files.names(in: folder)
        try #require(!before.contains("late.txt") && !before.contains("late"))
        let file = server.appending(path: "late.txt"), directory = server.appending(path: "late")
        try Data("keep".utf8).write(to: file)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let arrived = sandbox.snapshot()
        for name in ["late.txt", "late"] {
            await #expect(throws: (any Error).self) {
                _ = try await files.upload([local.url(name)], into: folder, stop: StopFlag()) { _ in }
            }
        }
        #expect(sandbox.snapshot() == arrived)
        _ = try await files.upload([local.url("late.txt"), local.url("late")], into: folder,
                                   replacing: ["late.txt", "late"], stop: StopFlag()) { _ in }
        #expect(try Data(contentsOf: file) == Data("late.txt".utf8))
        #expect(try Data(contentsOf: directory.appending(path: "inside")) == Data("late/inside".utf8))
        #expect(try Data(contentsOf: server.appending(path: "note.txt")) == Data("hello".utf8))
    }

    @Test func uploadingOverALinkReplacesTheLink() async throws {
        defer { cleanUp() }
        let outside = FileManager.default.temporaryDirectory.appending(path: "strata-target-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: outside) }
        try Data("untouched".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(atPath: server.appending(path: "report.txt").path, withDestinationPath: outside.path)
        let local = FileManager.default.temporaryDirectory.appending(path: "strata-up-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: local) }
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        try Data("new".utf8).write(to: local.appending(path: "report.txt"))
        await files.refresh(folder)
        _ = try await files.upload([local.appending(path: "report.txt")], into: folder, replacing: ["report.txt"], stop: StopFlag()) { _ in }
        #expect(try String(contentsOf: outside, encoding: .utf8) == "untouched")
        #expect(try String(contentsOf: server.appending(path: "report.txt"), encoding: .utf8) == "new")
        #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: server.appending(path: "report.txt").path)) == nil)
        // Nothing half-written is left next to it.
        #expect(try FileManager.default.contentsOfDirectory(atPath: server.path).filter { $0.contains(".strata-") }.isEmpty)
    }

    @Test func aFileThatGrewIsNotReadPastItsListedSize() async throws {
        defer { cleanUp() }
        await files.refresh(folder)
        // Bigger on the server now than when it was listed.
        try Data(repeating: 1, count: 3_000_000).write(to: server.appending(path: "big.bin"))
        let big = folder.appending(path: "big.bin")
        await #expect(throws: SFTPError.tooLarge) { try await files.fetch([big]) }
        #expect(copies.isPlaceholder(big))
    }

    @Test func copiedOutLinksLeadingOutsideAreDropped() throws {
        defer { cleanUp() }
        let out = FileManager.default.temporaryDirectory.appending(path: "strata-out-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: out) }
        let fm = FileManager.default
        try fm.createDirectory(at: out.appending(path: "copied/sub"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: out.appending(path: "copied/sub/file.txt"))
        try fm.createSymbolicLink(atPath: out.appending(path: "copied/inside").path, withDestinationPath: "sub/file.txt")
        try fm.createSymbolicLink(atPath: out.appending(path: "copied/sub/up-and-in").path, withDestinationPath: "../sub/file.txt")
        try fm.createSymbolicLink(atPath: out.appending(path: "copied/escape").path, withDestinationPath: "../../../.ssh/id_rsa")
        try fm.createSymbolicLink(atPath: out.appending(path: "copied/sub/absolute").path, withDestinationPath: "/etc/passwd")
        try ContainerCopies.finishCopyingOut(out.appending(path: "copied"), owned: TransferEngine.snapshotIdentities(out.appending(path: "copied")))
        let left = Set((fm.enumerator(atPath: out.appending(path: "copied").path)?.allObjects as? [String]) ?? [])
        #expect(left == ["sub", "sub/file.txt", "inside", "sub/up-and-in"])
    }

    @Test func theClipboardGetsAFinishedCopy() async throws {
        defer { cleanUp() }
        await files.refresh(folder)
        let picked = [folder.appending(path: "docs"), folder.appending(path: "note.txt"), folder.appending(path: "shortcut")]
        try await files.prepareForCopying(picked)
        let elsewhere = server.appending(path: "note.txt")
        let providers = CopyProviders(servers: files, containers: ContainerFiles(copies: ContainerCopyStore(root: cache.url("Containers"))))
        let staged = LazyCopies.stageForClipboard(picked + [elsewhere], copies: providers)
        defer { if let first = staged.first { try? FileManager.default.removeItem(at: first.deletingLastPathComponent()) } }
        // The link chosen on its own is left out; what isn't in a copy is itself.
        #expect(staged.map(\.lastPathComponent) == ["docs", "note.txt", "note.txt"])
        #expect(staged.last == elsewhere)
        let docs = staged[0], note = staged[1]
        #expect(docs.path.hasPrefix(providers.clipboardRoot.path) && note.path.hasPrefix(providers.clipboardRoot.path))
        #expect(!providers.contains(docs) && !copies.contains(note))
        #expect(try String(contentsOf: note, encoding: .utf8) == "hello")
        #expect(try String(contentsOf: docs.appending(path: "inside.txt"), encoding: .utf8) == "inside")
        // Ordinary files: writable, unlike in the copy.
        #expect(FileManager.default.isWritableFile(atPath: docs.appending(path: "inside.txt").path))
        // Nothing to stage: the same items back.
        #expect(LazyCopies.stageForClipboard([elsewhere], copies: providers) == [elsewhere])
    }

    @Test func mergingOutLeavesWhatWasThereAlone() throws {
        defer { cleanUp() }
        let base = FileManager.default.temporaryDirectory.appending(path: "strata-merge-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let fm = FileManager.default
        let source = base.appending(path: "copy/project"), destination = base.appending(path: "mine/project")
        try fm.createDirectory(at: source.appending(path: "src"), withIntermediateDirectories: true)
        try fm.createDirectory(at: destination.appending(path: "own"), withIntermediateDirectories: true)
        // From the server: a file and a link climbing out.
        try Data("new".utf8).write(to: source.appending(path: "src/new.txt"))
        try fm.createSymbolicLink(atPath: source.appending(path: "src/planted").path, withDestinationPath: "../../../.ssh/id_rsa")
        // Already there: the user's own link out, a read-only file, and a folder of theirs.
        try fm.createSymbolicLink(atPath: destination.appending(path: "own/dotfiles").path, withDestinationPath: "../../../dotfiles")
        try fm.createSymbolicLink(atPath: destination.appending(path: "shared").path, withDestinationPath: "/Users/Shared")
        try Data("keep".utf8).write(to: destination.appending(path: "locked.txt"))
        try fm.setAttributes([.posixPermissions: 0o444], ofItemAtPath: destination.appending(path: "locked.txt").path)
        // The merge: what the copy had, added to the folder that was there.
        try fm.createDirectory(at: destination.appending(path: "src"), withIntermediateDirectories: true)
        try fm.copyItem(at: source.appending(path: "src/new.txt"), to: destination.appending(path: "src/new.txt"))
        try fm.copyItem(at: source.appending(path: "src/planted"), to: destination.appending(path: "src/planted"))
        let owned = ["src", "src/new.txt", "src/planted"].reduce(into: [String: FileIdentity]()) {
            $0[destination.appending(path: $1).path] = FileIdentity.read(destination.appending(path: $1).path)
        }
        try ContainerCopies.finishCopyingOut(destination, owned: owned)
        let left = Set((fm.enumerator(atPath: destination.path)?.allObjects as? [String]) ?? [])
        #expect(left == ["own", "own/dotfiles", "shared", "locked.txt", "src", "src/new.txt"])
        let mode = try fm.attributesOfItem(atPath: destination.appending(path: "locked.txt").path)[.posixPermissions] as? Int
        #expect(mode == 0o444)
        try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: destination.appending(path: "locked.txt").path)
    }

    @Test func sizesAndSumsStaySane() {
        #expect(ListedEntry.saneSize(-5) == 0)
        #expect(ListedEntry.saneSize(.max) == 1 << 44)
        #expect(ListedEntry.saneSize(1234) == 1234)
        #expect([Int64.max, 1, 2].saturatingSum == .max)
        #expect([Int64(1), 2, 3].saturatingSum == 6)
        #expect(Array(repeating: Int64(1) << 44, count: 1_000_000).saturatingSum > 0)
        cleanUp()
    }

    @Test func pathsMapBothWays() {
        let top = copies.top(of: remote.id)
        #expect(RemoteCopies.remotePath(of: top, top: top) == "/")
        #expect(RemoteCopies.remotePath(of: top.appending(path: "srv/app"), top: top) == "/srv/app")
        #expect(RemoteCopies.url(forRemotePath: "/srv/../srv/app/", top: top) == top.appending(path: "srv/app"))
        #expect(copies.server(containing: top.appending(path: "x"))?.server.id == remote.id)
        #expect(copies.server(containing: copies.root.appending(path: ".fetching/x")) == nil)
        #expect(RemotePath.join("/", "a") == "/a")
        #expect(RemotePath.join("/a", "b") == "/a/b")
        #expect(RemotePath.parent("/a/b") == "/a")
        #expect(RemotePath.parent("/a") == "/")
        cleanUp()
    }

    // MARK: - Accented names

    // A Linux server tells "é" from "e" and a combining accent; a file URL always holds the second spelling, and
    // Swift's `==` takes them for one. So these compare bytes (`FilePathKey`).

    @Test(arguments: ["Caf\u{E9}", "Cafe\u{301}", "\u{301}Caf\u{E9}"])
    func accentedNamesReachTheServerAsItSpellsThem(_ name: String) async throws {
        defer { cleanUp() }
        let backend = ExactNameBackend(["/": [.folder(name), .folder("Other")], "/\(name)": [.file("\(name).txt")]])
        let files = RemoteFiles(copies: copies, backends: { _ in backend })
        let top = copies.top(of: remote.id)
        let opened = top.appending(path: name, directoryHint: .isDirectory), item = opened.appending(path: "\(name).txt")
        await files.refresh(top)
        await files.refresh(opened)
        #expect(copies.isPlaceholder(item))
        try await files.fetch([item])
        #expect(try Data(contentsOf: item) == Data("data".utf8))
        try await files.previewFolder(opened)
        #expect(try await files.names(in: opened) == ["\(name).txt"])

        let local = try TestTree("\(name).txt")
        _ = try await files.upload([local.url("\(name).txt")], into: opened, replacing: ["\(name).txt"], stop: StopFlag()) { _ in }
        _ = try await files.makeFolder(named: "new", in: opened)
        _ = try await files.rename(item, to: "renamed")
        _ = try await files.move([item], into: top.appending(path: "Other"))
        try await files.delete([item])
        try await files.delete([opened])
        let path = "/\(name)/\(name).txt"
        #expect(backend.changes.map(FilePathKey.init) == [
            "upload \(path)", "make /\(name)/new", "rename \(path) /\(name)/renamed", "rename \(path) /Other/\(name).txt",
            "remove \(path)", "remove /\(name)",
        ].map(FilePathKey.init))
        #expect(Set(backend.reads.map(FilePathKey.init)) == Set(["/", "/Other", "/\(name)", path].map(FilePathKey.init)))
    }

    @Test func ofTwoNamesDifferingOnlyInSpellingTheOneShownIsDeleted() async throws {
        defer { cleanUp() }
        let composed = "Caf\u{E9}", decomposed = "Cafe\u{301}"
        let backend = ExactNameBackend(["/": [.folder(composed), .folder(decomposed)]])
        let files = RemoteFiles(copies: copies, backends: { _ in backend })
        let top = copies.top(of: remote.id), shown = top.appending(path: composed)
        await files.refresh(top)
        try await files.delete([shown])
        // The other one takes its place in the copy, under its own spelling.
        backend.set("/", to: [.folder(decomposed)])
        await files.invalidate(top)
        await files.refresh(top)
        try await files.delete([shown])
        #expect(backend.changes.map(FilePathKey.init) == ["remove /\(composed)", "remove /\(decomposed)"].map(FilePathKey.init))
    }

    @Test func uploadingANameThatDiffersInCaseNeverReplacesTheOther() async throws {
        defer { cleanUp() }
        let backend = ExactNameBackend(["/": [.file("\u{E9}.txt")]])
        let files = RemoteFiles(copies: copies, backends: { _ in backend })
        let top = copies.top(of: remote.id), local = try TestTree("\u{C9}.txt")
        await files.refresh(top)
        _ = try await files.upload([local.url("\u{C9}.txt")], into: top, stop: StopFlag()) { _ in }
        #expect(backend.changes == ["upload /\u{C9}.txt"])
    }

    @Test func aNameNotOnTheServerIsMadeAsTyped() async throws {
        defer { cleanUp() }
        let backend = ExactNameBackend(["/": []])
        let files = RemoteFiles(copies: copies, backends: { _ in backend })
        _ = try await files.makeFolder(named: "Caf\u{E9}", in: copies.top(of: remote.id))
        #expect(backend.changes.map(FilePathKey.init) == [FilePathKey("make /Caf\u{E9}")])
    }

    @Test func anAccentedStartingFolderOpensBelowParentsThatCannotBeListed() async throws {
        defer { cleanUp() }
        let path = "/home/Caf\u{E9}", decomposed = "/home/Cafe\u{301}"
        let backend = ExactNameBackend([path: [.file("a.txt")]], denied: ["/", "/home", "/home/Priv\u{E9}"])
        let files = RemoteFiles(copies: copies, backends: { _ in backend })
        let top = copies.top(of: remote.id)
        let start = RemoteCopies.url(forRemotePath: path, top: top), item = start.appending(path: "a.txt")
        #expect(try await files.reveal(start))
        #expect(backend.reads.map(FilePathKey.init) == [decomposed, path].map(FilePathKey.init))
        #expect(copies.isPlaceholder(item))
        // The copy has the server's spelling from here on.
        try await files.delete([item])
        #expect(backend.changes.map(FilePathKey.init) == [FilePathKey("remove \(path)/a.txt")])
        #expect(try await files.reveal(RemoteCopies.url(forRemotePath: "/home/Th\u{E9}", top: top)) == false)
        await #expect(throws: SFTPError.self) {
            try await files.reveal(RemoteCopies.url(forRemotePath: "/home/Priv\u{E9}", top: top))
        }
    }
}

private extension ListedEntry {
    static func folder(_ name: String) -> ListedEntry {
        ListedEntry(name: name, kind: .directory, size: 0, mode: 0o755, modified: nil, linkTarget: "")
    }
    static func file(_ name: String) -> ListedEntry {
        ListedEntry(name: name, kind: .file, size: 4, mode: 0o600, modified: nil, linkTarget: "")
    }
}

/// Finds folders byte by byte, as Linux does, and notes each path it's given. Changes nothing.
private nonisolated final class ExactNameBackend: RemoteRelaySource, RemoteRelayDestination, @unchecked Sendable {
    private let lock = NSLock()
    private var folders: [FilePathKey: [ListedEntry]]
    private var changed: [String] = [], read: [String] = []
    var changes: [String] { lock.withLock { changed } }
    var reads: [String] { lock.withLock { read } }

    private let denied: Set<FilePathKey>

    init(_ folders: [String: [ListedEntry]], denied: [String] = []) {
        self.folders = Dictionary(uniqueKeysWithValues: folders.map { (FilePathKey($0), $1) })
        self.denied = Set(denied.map(FilePathKey.init))
    }
    func set(_ path: String, to entries: [ListedEntry]) { lock.withLock { folders[FilePathKey(path)] = entries } }
    private func note(_ change: String) { lock.withLock { changed.append(change) } }

    func home() async throws -> String { "/" }
    func list(_ path: String) async throws -> [ListedEntry] {
        try lock.withLock {
            read.append(path)
            if denied.contains(FilePathKey(path)) { throw SFTPError.status(SFTPError.permissionDenied, path) }
            guard let entries = folders[FilePathKey(path)] else { throw SFTPError.status(SFTPError.noSuchFile, path) }
            return entries
        }
    }
    func download(_ path: String, to destination: URL, limit: Int64, progress: @escaping @Sendable (Int64) -> Void, stop: StopFlag) async throws {
        lock.withLock { read.append(path) }
        try Data("data".utf8).write(to: destination, options: .withoutOverwriting)
    }
    func upload(_ source: URL, to path: String, modified: Date?, progress: @escaping @Sendable (Int64) -> Void, stop: StopFlag) async throws { note("upload \(path)") }
    func makeFolder(_ path: String) async throws { note("make \(path)") }
    func rename(_ path: String, to newPath: String) async throws { note("rename \(path) \(newPath)") }
    func remove(_ path: String, progress: RemoteChangeProgress) async throws { note("remove \(path)") }
    func kind(of path: String) async throws -> RemoteItemKind? {
        let name = RemotePath.name(path)
        let entry = lock.withLock {
            folders[FilePathKey(RemotePath.parent(path))]?.first { $0.name.utf8.elementsEqual(name.utf8) }
        }
        guard let entry else { return nil }
        return entry.kind == .file ? .file : .folder
    }
    func send(_ path: String, through pipe: RemoteRelayPipe, stop: StopFlag) async throws {
        lock.withLock { read.append(path) }
        try pipe.write(Data("data".utf8))
    }
    func receive(_ path: String, through pipe: RemoteRelayPipe, mayReplace: Bool, stop: StopFlag,
                 progress: @escaping @Sendable (Int64) -> Void) async throws {
        try await blocking {
            _ = try pipe.read(4)
            try pipe.verifyEnd()
        }
        note("receive \(path)")
    }
    var isAlive: Bool { true }
    func close() {}
}

/// No network or filesystem operations: hold the first list response and answer subsequent lists immediately.
private actor HeldListingBackend: RemoteBackend {
    let next: [ListedEntry]
    private(set) var calls = 0
    nonisolated let completions = Counter()
    private var first: CheckedContinuation<[ListedEntry], Error>?
    nonisolated let closes = Counter()
    private var started: CheckedContinuation<Void, Never>?

    init(next: [ListedEntry]) { self.next = next }
    func waitUntilStarted() async {
        if calls > 0 { return }
        await withCheckedContinuation { started = $0 }
    }
    func finishFirst(_ entries: [ListedEntry]) {
        first?.resume(returning: entries)
        first = nil
    }
    func failFirst(_ error: any Error) { first?.resume(throwing: error); first = nil }
    func list(_ path: String) async throws -> [ListedEntry] {
        calls += 1
        defer { completions.add(1) }
        if calls > 1 { return next }
        return try await withCheckedThrowingContinuation { continuation in
            first = continuation
            started?.resume()
            started = nil
        }
    }
    func home() async throws -> String { "/" }
    func download(_ path: String, to destination: URL, limit: Int64, progress: @escaping @Sendable (Int64) -> Void, stop: StopFlag) async throws { throw CocoaError(.featureUnsupported) }
    func upload(_ source: URL, to path: String, modified: Date?, progress: @escaping @Sendable (Int64) -> Void, stop: StopFlag) async throws { throw CocoaError(.featureUnsupported) }
    func makeFolder(_ path: String) async throws { throw CocoaError(.featureUnsupported) }
    func rename(_ path: String, to newPath: String) async throws { throw CocoaError(.featureUnsupported) }
    func remove(_ path: String, progress: RemoteChangeProgress) async throws { throw CocoaError(.featureUnsupported) }
    func kind(of path: String) async throws -> RemoteItemKind? { nil }
    nonisolated var isAlive: Bool { closes.value == 0 }
    nonisolated func close() { closes.add(1) }
}

/// Only writes the supplied download scratch file; the first download remains held even after cancellation.
private actor HeldDownloadBackend: RemoteBackend {
    private(set) var downloads = 0
    nonisolated let completions = Counter()
    private let mode: UInt32
    private var finished = false
    init(mode: UInt32 = 0o600) { self.mode = mode }
    private var held: CheckedContinuation<Void, Never>?
    private var started: CheckedContinuation<Void, Never>?
    func waitUntilStarted() async {
        if downloads > 0 { return }
        await withCheckedContinuation { started = $0 }
    }
    func finish() { finished = true; held?.resume(); held = nil }
    func list(_ path: String) async throws -> [ListedEntry] {
        [ListedEntry(name: "held.txt", kind: .file, size: 4, mode: mode, modified: nil, linkTarget: "")]
    }
    func download(_ path: String, to destination: URL, limit: Int64, progress: @escaping @Sendable (Int64) -> Void, stop: StopFlag) async throws {
        downloads += 1
        defer { completions.add(1) }
        if downloads == 1 && !finished {
            await withCheckedContinuation { continuation in
                held = continuation
                started?.resume(); started = nil
            }
        }
        if stop.isSet { throw CancellationError() }
        #expect(limit == 4)
        try Data("data".utf8).write(to: destination, options: .withoutOverwriting)
    }
    func home() async throws -> String { "/" }
    func upload(_ source: URL, to path: String, modified: Date?, progress: @escaping @Sendable (Int64) -> Void, stop: StopFlag) async throws { throw CocoaError(.featureUnsupported) }
    func makeFolder(_ path: String) async throws { throw CocoaError(.featureUnsupported) }
    func rename(_ path: String, to newPath: String) async throws { throw CocoaError(.featureUnsupported) }
    func remove(_ path: String, progress: RemoteChangeProgress) async throws { throw CocoaError(.featureUnsupported) }
    func kind(of path: String) async throws -> RemoteItemKind? { nil }
    nonisolated var isAlive: Bool { true }
    nonisolated func close() {}
}

struct ServerSpellingTests {
    private let composed = "Caf\u{E9}"
    private let decomposed = "Cafe\u{301}"
    private let identity = RemoteServer(id: UUID().uuidString, kind: .sftp, name: "Test", host: "test.invalid")
    private let cache: TestTree
    private let copies: RemoteCopyStore
    private let top: URL

    init() throws {
        cache = try TestTree("other/keep")
        let server = identity
        copies = RemoteCopyStore(root: cache.url("Servers"), server: { $0 == server.id ? server : nil })
        top = copies.top(of: server.id)
    }

    private func file(_ name: String, mode: UInt32 = 0o600) -> ListedEntry {
        ListedEntry(name: name, kind: .file, size: 4, mode: mode, modified: Date(timeIntervalSince1970: 1_600_000_000), linkTarget: "")
    }

    @Test func aLeadingCombiningMarkKeepsTheChildInItsParentForMovesAndDeletion() async throws {
        let name = "\u{301}" + composed
        let backend = ExactNameBackend(["/": [.folder("chosen"), .folder("other")], "/chosen": [.folder(name)]])
        let files = RemoteFiles(copies: copies, backends: { _ in backend })
        let parent = top.appending(path: "chosen"), child = parent.appending(path: name)
        await files.refresh(top)
        await files.refresh(parent)
        let path = "/chosen/" + name
        #expect(copies.serverPath(of: child, top: top).map(FilePathKey.init) == FilePathKey(path))
        #expect(RemotePath.parent(path) == "/chosen")
        #expect(FilePathKey(RemotePath.name(path)) == FilePathKey(name))
        #expect(try await files.move([parent], into: child).isEmpty)
        #expect(backend.changes.isEmpty)
        try await files.delete([child, parent])
        #expect(backend.changes == ["remove /chosen"])
        #expect(cache.snapshot().contains("other/keep"))
    }

    @Test func aSingleServerNameCannotIncludeASeparatorBeforeACombiningMark() async throws {
        let backend = ExactNameBackend(["/": [.folder("other"), file("chosen")]])
        let files = RemoteFiles(copies: copies, backends: { _ in backend })
        let name = "other/\u{301}leaf"
        await #expect(throws: RemoteError.self) { try await files.makeFolder(named: name, in: top) }
        await #expect(throws: RemoteError.self) { try await files.rename(top.appending(path: "chosen"), to: name) }
        #expect(backend.changes.isEmpty && backend.reads.isEmpty)
        #expect(cache.snapshot() == ["other/", "other/keep"])
    }

    @Test(arguments: [false, true])
    func aRemovedFolderForgetsSpellingsUnderALeadingMark(disconnect: Bool) async throws {
        let name = "\u{301}folder"
        let backend = ExactNameBackend(["/": [.folder(name), .folder("other")], "/" + name: [file(composed)],
                                        "/other": [file(composed)]])
        let files = RemoteFiles(copies: copies, backends: { _ in backend })
        let folder = top.appending(path: name), other = top.appending(path: "other")
        for directory in [top, folder, other] { await files.refresh(directory) }
        func spelling(in folder: URL) -> FilePathKey? {
            copies.serverPath(of: folder.appending(path: decomposed), top: top).map(FilePathKey.init)
        }
        try #require(spelling(in: folder) == FilePathKey("/" + name + "/" + composed))
        if disconnect {
            await files.discard(identity.id)
        } else {
            backend.set("/", to: [.folder("other")])
            await files.invalidate(top)
            await files.refresh(top)
        }
        #expect(spelling(in: folder) == FilePathKey("/" + name + "/" + decomposed))
        #expect(spelling(in: other) == FilePathKey("/other/" + (disconnect ? decomposed : composed)))
    }

    @Test func fetchingPreservesTheExactNameForTheNextChange() async throws {
        let backend = ExactNameBackend(["/": [file(composed), file(decomposed)]])
        let files = RemoteFiles(copies: copies, backends: { _ in backend })
        let item = top.appending(path: composed)
        await files.refresh(top)
        try await files.fetch([item])
        #expect(try Data(contentsOf: item) == Data("data".utf8))
        #expect(copies.displayPath(item)?.utf8.elementsEqual(("test.invalid:/" + composed).utf8) == true)
        try await files.delete([item])
        #expect(backend.changes.map(FilePathKey.init) == [FilePathKey("remove /" + composed)])
        #expect(cache.text("other/keep") == "other/keep")
    }

    @Test(arguments: ["\u{037E}", "\u{1FEF}"])
    func anASCIIPathCanRepresentADifferentServerName(_ mark: String) async throws {
        let name = "report" + mark + ".txt"
        let local = name.decomposedStringWithCanonicalMapping
        try #require(local.utf8.allSatisfy { $0 < 128 } && !local.utf8.elementsEqual(name.utf8))
        let backend = ExactNameBackend(["/": [file(name), file(local)]])
        let files = RemoteFiles(copies: copies, backends: { _ in backend })
        let item = top.appending(path: local)
        await files.refresh(top)
        try await files.fetch([item])
        #expect(backend.reads.map(FilePathKey.init) == [FilePathKey("/"), FilePathKey("/" + name)])
        #expect(copies.displayPath(item)?.utf8.elementsEqual(("test.invalid:/" + name).utf8) == true)
        try await files.delete([item])
        #expect(backend.changes.map(FilePathKey.init) == [FilePathKey("remove /" + name)])
        #expect(cache.text("other/keep") == "other/keep")
    }

    @Test func aDifferentSpellingWithTheSameSizeAndDateNeedsItsOwnDownload() async throws {
        let backend = ExactNameBackend(["/": [file(composed)]])
        let files = RemoteFiles(copies: copies, backends: { _ in backend })
        let item = top.appending(path: composed)
        await files.refresh(top)
        try await files.fetch([item])
        try #require(!copies.isPlaceholder(item))
        backend.set("/", to: [file(decomposed)])
        await files.invalidate(top)
        await files.refresh(top)
        #expect(copies.isPlaceholder(item))
        try await files.fetch([item])
        #expect(backend.reads.filter { $0 != "/" }.map(FilePathKey.init) == [composed, decomposed].map { FilePathKey("/" + $0) })
    }

    @Test(arguments: [false, true])
    func aHiddenSpellingCannotSetTheVisibleItemsPermissions(preview: Bool) async throws {
        let backend = ExactNameBackend(["/": [file(composed), file(decomposed, mode: 0o700)]])
        let files = RemoteFiles(copies: copies, backends: { _ in backend })
        let item = top.appending(path: composed)
        if preview {
            _ = try copies.prepare(identity)
            try await files.previewFolder(top)
        } else {
            await files.refresh(top)
        }
        try await files.fetch([item])
        let attributes = try FileManager.default.attributesOfItem(atPath: item.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o400)
    }

    @Test func aListedFolderNeverFallsBackToItsNamesake() async throws {
        let backend = ExactNameBackend(["/": [.folder(decomposed)], "/" + composed: [.file("wrong")]])
        let files = RemoteFiles(copies: copies, backends: { _ in backend })
        await files.refresh(top)
        let folder = top.appending(path: decomposed)
        #expect(try await !files.reveal(folder))
        #expect(backend.reads.map(FilePathKey.init) == [FilePathKey("/"), FilePathKey("/" + decomposed)])
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "wrong").path))
    }

    @Test func theStartingPathKeepsTheServersExactSpellingWhenBothExist() async throws {
        let backend = ExactNameBackend(["/" + composed: [.file("right")]])
        backend.set("/" + decomposed, to: [.file("wrong")])
        var saved = identity
        saved.path = "/" + composed
        let server = saved
        let store = RemoteCopyStore(root: copies.root, server: { $0 == server.id ? server : nil })
        let sessions = RemoteSessions(server: { $0 == server.id ? server : nil }, connect: { _ in backend }, changed: { _, _ in })
        let files = RemoteFiles(sessions: sessions, copies: store)
        let folder = try await RemoteBrowsing(sessions: sessions, files: files).open(server)
        #expect(backend.reads.map(FilePathKey.init) == [FilePathKey("/" + composed)])
        #expect(store.isPlaceholder(folder.appending(path: "right")))
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "wrong").path))
        await sessions.disconnect(server.id)
    }

    @Test(arguments: [true, false])
    func anInvalidatedReadCannotReplaceTheLastGoodListingOrReportItsError(fails: Bool) async throws {
        let waiting = HeldListingBackend(next: [])
        let unavailable = ExactNameBackend([:], denied: ["/"])
        let files = RemoteFiles(copies: copies, backends: { _ in
            if await waiting.calls == 0 { return waiting }
            return unavailable
        })
        let previous = try copies.prepare(identity).appending(path: "previous")
        try Data("kept".utf8).write(to: previous)
        let problems = CopyListingProblems(root: copies.root)
        let request = Task { await files.refresh(top) }
        await waiting.waitUntilStarted()
        await files.invalidate(top)
        if fails {
            await waiting.failFirst(CocoaError(.fileReadUnknown))
        } else {
            await waiting.finishFirst([.file("late")])
        }
        await request.value
        #expect(unavailable.reads == ["/"])
        #expect(problems.count == 1)
        #expect(TestTree.listing(of: top) == ["previous"])
        #expect(try String(contentsOf: previous, encoding: .utf8) == "kept")
    }

    @Test func aReplacedFolderLosesItsChildrenAndTheOldListingCannotBringThemBack() async throws {
        let backend = ExactNameBackend(["/": [.folder(composed), .file("other")], "/" + composed: [.file("old")]])
        let waiting = HeldListingBackend(next: [])
        let hold = Mutex(false)
        let files = RemoteFiles(copies: copies, backends: { _ in
            if hold.withLock({ $0 }) { return waiting }
            return backend
        })
        let folder = top.appending(path: composed)
        await files.refresh(top)
        await files.refresh(folder)
        try #require(copies.isPlaceholder(folder.appending(path: "old")))
        await files.invalidate(folder)
        hold.withLock { $0 = true }
        let request = Task { await files.refresh(folder) }
        await waiting.waitUntilStarted()
        hold.withLock { $0 = false }
        backend.set("/", to: [.folder(decomposed), .file("other")])
        backend.set("/" + decomposed, to: [.file("new")])
        try await files.previewFolder(top)
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "old").path))
        await waiting.finishFirst([.file("stale")])
        await request.value
        await files.refresh(folder)
        #expect(copies.isPlaceholder(folder.appending(path: "new")))
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "stale").path))
        #expect(copies.isPlaceholder(top.appending(path: "other")))
    }

    enum PendingChange: CaseIterable { case deletion, rename, moveSource, moveDestination, creation, upload, replacement, relay }

    @Test func aQueuedRenameCannotSwitchToTheNextListing() async throws {
        let env = try IndependentEnvironment(), queue = env.services.transfers
        let backend = ExactNameBackend(["/": [file(composed), file("other")]])
        let files = RemoteFiles(copies: copies, backends: { _ in backend })
        await files.refresh(top)
        let item = top.appending(path: composed)
        let change = RemoteChange.rename(item, to: "changed")
        let job = RemoteChangeJob(change, server: identity, files: files)
        backend.set("/", to: [file(decomposed), file("other")])
        await files.invalidate(top)
        await files.refresh(top)
        try #require(queue.add(job))
        await job.finished()
        #expect(job.state == .cancelled && backend.changes.isEmpty)
    }

    @Test(arguments: [false, true])
    func aQueuedUploadKeepsBothEndsOfTheTransfer(remoteSource: Bool) async throws {
        let backend = ExactNameBackend(["/": [.folder(composed), .folder("other")], "/" + composed: [file("item")], "/other": []])
        let files = RemoteFiles(copies: copies, backends: { _ in backend })
        let providers = CopyProviders(servers: files, containers: ContainerFiles(copies: ContainerCopyStore(root: cache.url("containers"))))
        await files.refresh(top)
        let selected = top.appending(path: composed)
        let source = remoteSource ? selected.appending(path: "item") : cache.url("other/keep")
        let destination = remoteSource ? top.appending(path: "other") : selected
        let job = RemoteUploadJob([source], into: destination, expected: identity, files: files, copies: providers,
                                  selected: .init(names: copies.nameSnapshot, servers: [identity.id: identity]))
        backend.set("/", to: [.folder(decomposed), .folder("other")])
        backend.set("/" + decomposed, to: [file("item")])
        await files.invalidate(top)
        await files.refresh(top)
        job.start()
        await job.finished()
        #expect(job.state == .cancelled && backend.changes.isEmpty)
    }

    @Test(arguments: [false, true])
    func anUploadKeepsItsQueueUntilItFinishesAndReleasesItsCallbacks(cancel: Bool) async throws {
        let env = try IndependentEnvironment(), backend = RecordingBackend()
        let files = RemoteFiles(copies: copies, backends: { _ in backend })
        let providers = CopyProviders(servers: files, containers: ContainerFiles(copies: ContainerCopyStore(root: cache.url("containers"))))
        var queue: TransferQueue? = TransferQueue(preferences: env.preferences, history: env.services.transfers.history, copies: providers)
        weak let owner = queue
        let job = RemoteUploadJob([cache.url("other/keep")], into: top, expected: identity, files: files, copies: providers,
                                  selected: .init(names: copies.nameSnapshot, servers: [identity.id: identity]))
        var finishes = 0
        job.onFinish = { _ in finishes += 1 }
        queue?.add(job)
        queue?.add(job)
        queue = nil
        #expect(owner?.jobs.count == 1)
        if cancel { job.cancel() }
        await job.finished()
        #expect(finishes == 1 && job.onChange == nil && job.onFinish == nil)
        #expect(job.state == (cancel ? .cancelled : .finished))
        #expect(backend.changes == (cancel ? [] : ["upload /keep"]))
        let deadline = ContinuousClock.now + .seconds(10)
        while owner != nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(owner == nil)
    }

    enum SecondSource: CaseIterable { case original, changedName, changedServer, duplicate, webAddress }

    @Test(arguments: SecondSource.allCases)
    func mixedUploadsCheckTheWholeBatchBeforeSendingTheFirstFile(_ second: SecondSource) async throws {
        let destination = top.appending(path: "other")
        let backend = ExactNameBackend(["/": [.folder(composed), .folder("other")], "/" + composed: [file("item")], "/other": []])
        let connections = Mutex(0)
        let files = RemoteFiles(copies: copies, backends: { _ in
            connections.withLock { $0 += 1 }
            return backend
        })
        let providers = CopyProviders(servers: files, containers: ContainerFiles(copies: ContainerCopyStore(root: cache.url("containers"))))
        let name = second == .duplicate ? "keep" : "item"
        var remote = top.appending(path: composed).appending(path: name)
        if second == .webAddress { remote = try #require(URL(string: "https://fixture.invalid" + remote.path(percentEncoded: true))) }
        copies.spellings.record(.init(visible: [.folder(composed)]), at: "/", under: top)
        var saved = identity
        if second == .changedServer { saved.host = "old.invalid" }
        let selection = RemoteUploadSelection(names: copies.nameSnapshot, servers: [identity.id: saved])
        let job = RemoteUploadJob([cache.url("other/keep"), remote], into: destination, expected: identity,
                                  files: files, copies: providers, selected: selection)
        if second == .changedName { copies.spellings.record(.init(visible: [.folder(decomposed)]), at: "/", under: top) }
        job.start()
        await job.finished()
        if second == .original {
            #expect(job.state == .finished && backend.changes == ["upload /other/keep", "receive /other/item"])
            #expect(job.createdItems.map(\.lastPathComponent) == ["keep", "item"])
        } else {
            #expect(job.state == (second == .duplicate || second == .webAddress ? .failed : .cancelled))
            #expect(connections.withLock { $0 } == 0 && backend.changes.isEmpty)
        }
        #expect(cache.snapshot().contains("other/keep"))
    }

    @Test(arguments: PendingChange.allCases)
    func aDifferentSpellingWhileConnectingCancelsThePendingChange(_ change: PendingChange) async throws {
        let original: ListedEntry = change == .replacement ? file(composed) : .folder(composed)
        let changed: ListedEntry = change == .replacement ? file(decomposed) : .folder(decomposed)
        let backend = ExactNameBackend(["/": [original, .folder("other")], "/" + composed: [file("item")], "/other": [file("keep")]])
        let selected = top.appending(path: composed)
        let other = top.appending(path: "other")
        let item = selected.appending(path: "item")
        copies.spellings.record(.init(visible: [original]), at: "/", under: top)
        let files = RemoteFiles(copies: copies, backends: { [copies, top] _ in
            copies.spellings.record(.init(visible: [changed]), at: "/", under: top)
            return backend
        })
        let source = cache.url("other/keep")
        let replacement = cache.url(composed)
        try Data([1]).write(to: replacement)
        await #expect(throws: CancellationError.self) {
            switch change {
            case .deletion: try await files.delete([item])
            case .rename: _ = try await files.rename(item, to: "changed")
            case .moveSource: _ = try await files.move([item], into: other)
            case .moveDestination: _ = try await files.move([other.appending(path: "keep")], into: selected)
            case .creation: _ = try await files.makeFolder(named: "new", in: selected)
            case .upload: _ = try await files.upload([source], into: selected, stop: StopFlag(), progress: { _ in })
            case .replacement:
                _ = try await files.upload([replacement], into: top, replacing: [composed], stop: StopFlag(), progress: { _ in })
            case .relay:
                _ = try await files.relay(item, from: identity, into: other, expected: identity, replacing: [], stop: StopFlag(), progress: { _ in })
            }
        }
        #expect(backend.changes.isEmpty)
    }

    enum ReopenedTarget: CaseIterable { case original, notListedYet, otherFolder, otherFile }

    @Test(arguments: ReopenedTarget.allCases)
    func aResumedReplacementStillBelongsToTheApprovedPath(_ reopened: ReopenedTarget) async throws {
        let env = try IndependentEnvironment(), queue = env.services.transfers
        let server = RemoteServer(id: UUID().uuidString, kind: .s3, name: "test", host: "storage.example", bucket: "bucket",
                                  region: "auto", accessKeyID: "test12345")
        let store = RemoteCopyStore(root: cache.url("objects")) { _ in server }
        let top = store.top(of: server.id), folder = top.appending(path: composed)
        store.spellings.record(.init(visible: [file(composed)]), at: "/" + composed, under: top)
        let source = cache.url(decomposed)
        try Data().write(to: source)
        let handle = try FileHandle(forWritingTo: source)
        try handle.truncate(atOffset: UInt64(S3Client.multipartThreshold))
        try handle.close()
        let unavailable = RemoteFiles(copies: store, backends: { _ in throw RemoteError.unknownServer })
        let providers = CopyProviders(servers: unavailable, containers: ContainerFiles(copies: ContainerCopyStore(root: cache.url("containers"))))
        let original = TransferQueue(preferences: env.preferences, history: queue.history, copies: providers)
        let upload = RemoteUploadJob([source], into: folder, expected: server, replacing: [composed], files: unavailable,
                                     copies: providers, selected: .init(names: store.nameSnapshot, servers: [server.id: server]))
        original.add(upload)
        await upload.finished()
        try #require(upload.state == .failed && upload.ticket != nil)

        let restored = RemoteCopyStore(root: store.root) { _ in server }
        let parent = reopened == .otherFolder ? decomposed : composed
        let child = reopened == .otherFile ? decomposed : composed
        if reopened != .notListedYet { restored.spellings.record(.init(visible: [file(child)]), at: "/" + parent, under: top) }
        let backend = RecordingBackend()
        try await queue.restoreUploads(files: RemoteFiles(copies: restored, backends: { _ in backend }))
        let job = try #require(queue.jobs.first as? RemoteUploadJob)
        job.resume()
        await job.finished()
        if reopened == .original || reopened == .notListedYet {
            #expect(job.state == .finished)
            #expect(backend.changes.map(FilePathKey.init) == [FilePathKey("upload /" + composed + "/" + composed)])
        } else {
            #expect(job.state == .failed && backend.changes.isEmpty)
        }
    }

    @MainActor @Test func deletionCannotSwitchToAReplacementBetweenConfirmationAndExecution() async throws {
        let backend = ExactNameBackend(["/": [.file("other"), file(composed)]])
        let files = RemoteFiles(copies: copies, backends: { _ in backend })
        await files.refresh(top)
        let selected = [top.appending(path: "other"), top.appending(path: composed)]
        let plan = try #require(ServerDeletionPlan(selected, on: identity, copies: copies))
        let change = RemoteChange.delete(plan.items, paths: plan.paths)
        backend.set("/", to: [.file("other"), file(decomposed)])
        await files.invalidate(top)
        await files.refresh(top)
        await #expect(throws: CancellationError.self) {
            _ = try await change.perform(files, identity, RemoteChangeProgress(), copies.nameSnapshot)
        }
        #expect(backend.changes.isEmpty)
    }

    @Test func spellingsBelongToTheirCopiesAndExpireOnRemoval() async throws {
        let server = identity
        let second = RemoteCopyStore(root: cache.url("second"), server: { $0 == server.id ? server : nil })
        let otherTop = second.top(of: identity.id)
        let first = ExactNameBackend(["/": [file(composed)]]), other = ExactNameBackend(["/": [file(decomposed)]])
        let files = RemoteFiles(copies: copies, backends: { _ in first })
        await files.refresh(top)
        await RemoteFiles(copies: second, backends: { _ in other }).refresh(otherTop)
        let item = top.appending(path: decomposed), neighbor = otherTop.appending(path: composed)
        #expect(copies.serverPath(of: item, top: top).map(FilePathKey.init) == FilePathKey("/" + composed))
        #expect(second.serverPath(of: neighbor, top: otherTop).map(FilePathKey.init) == FilePathKey("/" + decomposed))
        await files.discard(identity.id)
        #expect(copies.serverPath(of: item, top: top).map(FilePathKey.init) == FilePathKey("/" + decomposed))
        #expect(second.isPlaceholder(neighbor))
    }

    @Test func aLatePreviewCannotReplaceANewerFolderListing() async throws {
        let waiting = HeldListingBackend(next: [])
        let newer = ExactNameBackend(["/": [file(composed)]])
        let hold = Mutex(true)
        let files = RemoteFiles(copies: copies, backends: { _ in
            if hold.withLock({ $0 }) { return waiting }
            return newer
        })
        _ = try copies.prepare(identity)
        let preview = Task { try await files.previewFolder(top) }
        await waiting.waitUntilStarted()
        hold.withLock { $0 = false }
        await files.refresh(top)
        await waiting.finishFirst([file(decomposed), .file("stale")])
        await #expect(throws: CancellationError.self) { try await preview.value }
        let item = top.appending(path: composed)
        #expect(copies.serverPath(of: item, top: top).map(FilePathKey.init) == FilePathKey("/" + composed))
        #expect(!FileManager.default.fileExists(atPath: top.appending(path: "stale").path))
    }

    @Test func anOldDownloadNeverSatisfiesANewSpelling() async throws {
        let backend = ExactNameBackend(["/": [file(composed)]])
        let waiting = HeldDownloadBackend()
        let hold = Mutex(false)
        let files = RemoteFiles(copies: copies, backends: { _ in
            if hold.withLock({ $0 }) { return waiting }
            return backend
        })
        let item = top.appending(path: composed)
        await files.refresh(top)
        hold.withLock { $0 = true }
        let previous = Task { try await files.fetch([item]) }
        await waiting.waitUntilStarted()
        hold.withLock { $0 = false }
        backend.set("/", to: [file(decomposed)])
        await files.invalidate(top)
        await files.refresh(top)
        let replacement = Task { try await files.fetch([item]) }
        // Release the old response only after the new caller has joined it or started its own read.
        let expected = FilePathKey("/" + decomposed)
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while await files.fetches.waiterCount(for: item.path) < 2 && !backend.reads.map(FilePathKey.init).contains(expected) && .now < deadline {
            await Task.yield()
        }
        await waiting.finish()
        await #expect(throws: CancellationError.self) { try await previous.value }
        try await replacement.value
        #expect(backend.reads.map(FilePathKey.init).contains(expected))
        #expect(!copies.isPlaceholder(item))
    }

    @Test func anUploadDecisionAppliesToOneExactNameInOneListing() async throws {
        let backend = ExactNameBackend(["/": [file(decomposed)]])
        let local = try TestTree("first", composed, "elsewhere/" + composed)
        let files = RemoteFiles(copies: copies, backends: { _ in backend })
        await files.refresh(top)
        await #expect(throws: CancellationError.self) {
            _ = try await files.upload([local.url("first"), local.url(composed)], into: top,
                                       replacing: [composed], stop: StopFlag()) { _ in }
        }
        await #expect(throws: RemoteError.self) {
            _ = try await files.upload([local.url(composed), local.url("elsewhere/" + composed)], into: top,
                                       replacing: [decomposed], stop: StopFlag()) { _ in }
        }
        #expect(backend.changes.isEmpty)
    }

    @Test func aRelayReadsAndReplacesTheExactNamesOnBothSides() async throws {
        let backend = ExactNameBackend(["/": [.folder("in"), .folder("out")], "/in": [file(composed)], "/out": [file(decomposed)]])
        let files = RemoteFiles(copies: copies, backends: { _ in backend })
        let source = top.appending(path: "in"), destination = top.appending(path: "out")
        await files.refresh(source)
        await files.refresh(destination)
        // A later live listing puts the hidden folder first. It must not supply the file's metadata.
        backend.set("/in", to: [.folder(decomposed), file(composed)])
        let landed = try await files.relay(source.appending(path: composed), from: identity, into: destination,
                                           expected: identity, replacing: [decomposed], stop: StopFlag(), progress: { _ in })
        #expect(landed != nil)
        #expect(backend.reads.map(FilePathKey.init).contains(FilePathKey("/in/" + composed)))
        #expect(backend.changes.map(FilePathKey.init) == [FilePathKey("receive /out/" + decomposed)])
    }

    @Test func aKnownParentKeepsItsSpellingDuringDirectChildLookup() async throws {
        let leaf = "Th\u{E9}"
        let parent = "/" + decomposed, full = parent + "/" + leaf
        let backend = ExactNameBackend(["/": [.folder(decomposed)], full: [.file("a")]])
        let files = RemoteFiles(copies: copies, backends: { _ in backend })
        await files.refresh(top)
        let folder = RemoteCopies.url(forRemotePath: full, top: top)
        #expect(try await files.reveal(folder))
        #expect(backend.reads.last.map(FilePathKey.init) == FilePathKey(full))
        #expect(copies.isPlaceholder(folder.appending(path: "a")))
    }

    @Test func aSuccessfulStartingFolderLookupDoesNotReportTheFirstMiss() async throws {
        let backend = ExactNameBackend(["/" + composed: [.file("a")]])
        let files = RemoteFiles(copies: copies, backends: { _ in backend })
        let folder = RemoteCopies.url(forRemotePath: "/" + composed, top: top)
        let problems = CopyListingProblems(root: copies.root)
        #expect(try await files.reveal(folder))
        #expect(problems.count == 0)
    }
}
