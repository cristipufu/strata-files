import AppKit
import Testing
@testable import Strata
@testable import StrataArchives
@testable import StrataFiles
@testable import StrataModel
@testable import StrataQueue
@testable import StrataSupport

@MainActor struct ExternalArchiveTests {
    private func cachedCopy(of archive: URL) throws -> URL {
        let folder = try #require(ArchiveCache.folder(for: archive))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try ArchiveCache.finish(folder, from: archive)
        return folder
    }

    private func finishedBrowse(in queue: TransferQueue) async throws -> ArchiveJob {
        let deadline = ContinuousClock.now.advanced(by: .seconds(20))
        while queue.jobs.isEmpty && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        let job = try #require(queue.jobs.first as? ArchiveJob)
        await job.finished()
        #expect(queue.jobs.count == 1 && job.isBrowse && queue.history.entries.isEmpty)
        return job
    }

    /// Each sample contains the same file. Fixed bytes keep the tests independent of installed archive tools.
    nonisolated enum Sample: String, CaseIterable {
        case zip, rar, sevenZip = "7z", compressedTar = "tar.gz"

        static let path = "two/nested.txt"
        static let payload = Data("inside the archive".utf8)

        var bytes: Data? {
            switch self {
            case .zip: StoredZIP.make([(Self.path, Self.payload)])
            case .rar:
                Data(base64Encoded: "UmFyIRoHAM+QcwAADQAAAAAAAACoKnQAgC4AEgAAABIAAAADIha1PSy1n1cUMA4ApIEAAHR3by9uZXN0ZWQudH"
                    + "h0aW5zaWRlIHRoZSBhcmNoaXZlxD17AEAHAA==")
            case .sevenZip:
                Data(base64Encoded: "N3q8ryccAANYsOOHHAAAAAAAAAB0AAAAAAAAADsCA40ANJuKzTYDgR7Pz5EicwfK+lZnmL4g9//7WBAAAQQGAA"
                    + "EJHAAHCwEAASMDAQEFXQAAgAAMEgAICgEiFrU9AAAFAREfAHQAdwBvAC8AbgBlAHMAdABlAGQALgB0AHgAdAAA"
                    + "ABQKAQAAQLoZ4FvbARIKAQCp4cs02IrdARMKAQAAQLoZ4FvbARUGAQAggKSBAAA=")
            case .compressedTar:
                Data(base64Encoded: "H4sIAAAAAAAC/+3NSw6CQBCE4T7KnEBbQDkPgU6YzZgwzeP4Dm5M3GNC/L9NVWpTvj6vybLbcPHN5RBaPJrmnc"
                    + "V3qlbVp+/7Te9tLUHlB+bs3VTu5T/FlONgwUcL3dSPcTEBAAAAAAAAAAAAAAAAAJzACw7LkHcAKAAA")
            }
        }
    }

    @Test(.archiveWorkerApp, arguments: Sample.allCases)
    func aDocumentOpenBrowsesAReadOnlyCopyWithoutExtractingBesideIt(_ sample: Sample) async throws {
        let fixture = try NavigationFixture()
        defer { fixture.close() }
        let tree = fixture.tree, services = fixture.environment.services
        let archive = tree.url("one/two.\(sample.rawValue)")
        let bytes = try #require(sample.bytes)
        try bytes.write(to: archive)
        let before = tree.snapshot()
        let copy = try #require(ArchiveCache.folder(for: archive))
        defer { ArchiveCache.remove(copy.deletingLastPathComponent()) }
        fixture.environment.preferences.openArchivesAsFolders = false
        let window = fixture.delegate.openWindow(at: tree.url("last"), secondPane: tree.url("other"))
        await fixture.settle()
        let left = window.panes[0], right = window.panes[1]
        window.activate(left)
        fixture.delegate.application(NSApp, open: [archive])
        await left.opening.task?.value
        try #require(left.location != archive.deletingLastPathComponent().lexicallyStandardized)
        window.activate(right)
        await left.browser.fetches.action?.value
        let job = try await finishedBrowse(in: services.transfers)
        await fixture.settle()

        #expect(job.state == .finished && fixture.windows.alerts.isEmpty)
        #expect(left.location == copy.lexicallyStandardized && left.browser.isInsideArchive)
        #expect(try Data(contentsOf: copy.appending(path: Sample.path)) == Sample.payload)
        #expect(window.pane === right && right.location == tree.url("other").lexicallyStandardized)
        #expect(window.navigateHistory(.back, in: left))
        #expect(left.location == tree.url("last").lexicallyStandardized && left.history.back.isEmpty)
        #expect(tree.snapshot() == before)
        #expect(tree.text("one/two/nested.txt") == "one/two/nested.txt")
        #expect(try Data(contentsOf: archive) == bytes)
    }

    @Test(.archiveWorkerApp, arguments: [false, true])
    func damagedAndEncryptedArchivesLeaveThePaneAndFilesAlone(encrypted: Bool) async throws {
        let fixture = try NavigationFixture()
        defer { fixture.close() }
        let tree = fixture.tree
        let archive = tree.url("one/problem.zip")
        let bytes = try encrypted ? #require(StoredZIP.mixedEncryption) : Data("damaged ZIP".utf8)
        try bytes.write(to: archive)
        let before = tree.snapshot()
        let window = fixture.delegate.openWindow(at: tree.url("last"))
        await fixture.settle()
        fixture.delegate.application(NSApp, open: [archive])
        await window.pane.opening.task?.value
        await window.browser.fetches.action?.value
        let job = try await finishedBrowse(in: fixture.environment.services.transfers)

        #expect(job.state == .failed && job.result == nil && ArchiveCache.existing(for: archive) == nil)
        #expect(window.location == tree.url("last").lexicallyStandardized && window.pane.history.back.isEmpty)
        let alert = try #require(fixture.windows.alerts.first)
        #expect(fixture.windows.alerts.count == 1 && alert.window === window.window)
        #expect(alert.message.contains(archive.lastPathComponent) && alert.detail == job.errorMessage)
        if encrypted { #expect(alert.detail == ArchiveReadError.passwordProtected(archive.lastPathComponent)) }
        #expect(tree.snapshot() == before)
        #expect(try Data(contentsOf: archive) == bytes)
    }

    @Test func aLaunchGroupsOrdinarySiblingsAndOpensEachDistinctArchiveOnce() async throws {
        let fixture = try NavigationFixture(previousSession: Workspace(name: "", tabs: [["/old", "/other"]]))
        defer { fixture.close() }
        fixture.environment.preferences.reopenWindows = true
        let tree = fixture.tree
        try tree.add(["one/first.Tar.GZ", "one/second.7z", "one/plain.gz"])
        let before = tree.snapshot()
        let first = tree.url("one/first.Tar.GZ"), second = tree.url("one/second.7z")
        let firstCopy = try cachedCopy(of: first)
        defer { ArchiveCache.remove(firstCopy.deletingLastPathComponent()) }
        let secondCopy = try cachedCopy(of: second)
        defer { ArchiveCache.remove(secondCopy.deletingLastPathComponent()) }
        let link = try #require(StrataLink.open([first, tree.url("one/file.txt")]))
        let event = [first, link, second, tree.url("one/plain.gz"), first, tree.url("one/second.txt")]
        fixture.delegate.application(NSApp, open: event)
        await fixture.delegate.openFirstWindows()
        await fixture.environment.services.windowSession.firstOpening.task?.value
        for controller in fixture.controllers { await controller.browser.fetches.action?.value }
        await fixture.settle()

        try #require(fixture.controllers.count == 3)
        #expect(fixture.windows.grouping == [.separate, .systemPreference, .systemPreference])
        #expect(fixture.controllers.allSatisfy { $0.isDualPane })
        #expect(fixture.controllers.allSatisfy { $0.panes.last?.location.path == tree.url("one").lexicallyStandardized.path })
        #expect(fixture.controllers[0].location == firstCopy.lexicallyStandardized)
        #expect(fixture.controllers[2].location == secondCopy.lexicallyStandardized)
        let siblings = fixture.controllers[1]
        #expect(siblings.location.path == tree.url("one").lexicallyStandardized.path)
        #expect(Set(siblings.browser.selectedURLs.map(\.lastPathComponent)) == ["first.Tar.GZ", "file.txt", "plain.gz", "second.txt"])
        #expect(fixture.windows.activations == 1)
        #expect(fixture.environment.services.transfers.jobs.isEmpty)
        #expect(tree.snapshot() == before)
    }

    @Test func revealAndPathCommandsKeepArchivesSelected() async throws {
        let fixture = try NavigationFixture()
        defer { fixture.close() }
        let tree = fixture.tree
        try tree.add(["one/写真 #1? & 50%+extra.rar"])
        let archive = tree.url("one/写真 #1? & 50%+extra.rar")
        let window = fixture.delegate.openWindow(at: tree.url("last"))
        let link = try #require(StrataLink.open([tree.url("one/"), archive]))
        #expect(link.scheme == "stratafiles" && link.host == "open")
        let paths = StrataLink.files(in: link)
        #expect(paths.map(\.path) == [tree.url("one").path, archive.path])
        #expect(paths.first?.hasDirectoryPath == true)
        fixture.delegate.application(NSApp, open: [link])
        await window.pane.opening.task?.value
        await fixture.settle()
        #expect(window.browser.selectedURLs.map(\.path) == [archive.path])

        window.navigate(to: tree.url("last"))
        await fixture.delegate.revealInStrata([archive]).value
        await fixture.settle()
        #expect(window.browser.selectedURLs.map(\.path) == [archive.path])
        #expect(fixture.controllers.count == 1 && fixture.environment.services.transfers.jobs.isEmpty)
    }

    @Test func onlyArchiveDocumentsEnterTheBrowser() async throws {
        let suffixes = ["ZIP", "rar", "7z", "tar", "tgz", "tbz", "tbz2", "txz", "tzst", "tlz",
                        "tar.gz", "tar.bz2", "tar.xz", "tar.zst", "tar.lz", "tar.lzma", "tar.Z"]
        let names = suffixes.map { "example." + $0 }
        let ordinary = ["a.jar", "a.iso", "a.apk", "a.cab", "a.gz", "a.xz", "a.bz2", "a.zst", "a.zip.txt", "a.pdf"]
        let tree = try TestTree(names + ordinary + ["directory.zip/", "link.rar -> directory.zip"])
        let pipe = tree.url("pipe.7z"), alias = tree.url("alias.zip")
        try #require(mkfifo(pipe.path, 0o600) == 0)
        try URL.writeBookmarkData(try tree.url(names[0]).bookmarkData(options: .suitableForBookmarkFile), to: alias)
        let before = tree.snapshot()
        let files = (names + ordinary).map(tree.url) + [pipe, alias, tree.url("missing.zip"), tree.url("directory.zip"), tree.url("link.rar")]
        let locations = try await ExternalLocation.read(files, action: .openDocuments(at: IndexSet(files.indices)))

        #expect(locations.compactMap(\.archive).map(\.lastPathComponent) == names)
        let selected = locations.filter { $0.archive == nil }.flatMap(\.selection)
        #expect(Set(selected.map(\.lastPathComponent)) == Set(ordinary + ["pipe.7z", "alias.zip", "missing.zip"]))
        #expect(locations.suffix(2).map(\.folder.lastPathComponent) == ["directory.zip", "link.rar"])
        #expect(tree.snapshot() == before)
    }

    @Test func anUnansweredDiskNeverTriggersBrowsingByExtensionAlone() async throws {
        let tree = try TestTree("file.zip")
        let archive = tree.url("file.zip")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let paths = await ExternalPath.read([archive], action: .openDocuments(at: [0]), within: .zero, reader: { _ in
            release.wait()
            return .item
        }, disk: { _ in "held" })
        let location = try #require(ExternalLocation.grouped(paths).first)
        #expect(location.archive == nil && location.selection == [archive])
    }

    enum Interruption: CaseIterable { case newerRequest, tabSwitch, navigateBack, close }

    @Test(arguments: Interruption.allCases)
    func aDocumentCannotNavigateAfterItsPathReadIsReplaced(_ interruption: Interruption) async throws {
        let fixture = try NavigationFixture()
        defer { fixture.close() }
        let tree = fixture.tree
        try tree.add(["one/file.zip"])
        let archive = tree.url("one/file.zip")
        let copy = try cachedCopy(of: archive)
        defer { ArchiveCache.remove(copy.deletingLastPathComponent()) }
        let window = fixture.delegate.openWindow(at: tree.url("last"))
        await fixture.settle()
        let origin = window.pane, other = tree.url("other")
        let (locations, reply) = AsyncStream<ExternalLocation>.makeStream()
        var lookup: Task<Void, Never>?, replacement: Task<Void, Never>?
        await fixture.delegate.navigate([archive], action: .openDocuments(at: [0]), completion: { result in
            guard case .success = result else { Issue.record("The document did not reach its pane"); return }
            lookup = origin.browser.fetches.action
            switch interruption {
            case .newerRequest:
                replacement = fixture.delegate.openFiles([other]) { _, _ in
                    for await location in locations { return [location] }
                    throw CancellationError()
                }
            case .tabSwitch:
                _ = window.openPaneTab(at: tree.url("other"))
                window.focusTab(origin)
            case .navigateBack:
                window.navigate(to: tree.url("other"))
                window.goBack(nil)
            case .close:
                window.close()
            }
        }).value
        await lookup?.value
        #expect(lookup?.isCancelled == true)
        #expect(origin.location == tree.url("last").lexicallyStandardized)
        reply.yield(ExternalLocation(folder: other))
        reply.finish()
        if let replacement {
            await replacement.value
            #expect(origin.location == other.lexicallyStandardized)
        }
        #expect(fixture.environment.services.transfers.jobs.isEmpty)
    }
}
