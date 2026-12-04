import AppKit
import Testing
@testable import Strata
@testable import StrataFiles
@testable import StrataQueue

@MainActor struct ArchiveOpeningOwnershipTests {
    private final class Pane: ArchiveOpeningPane {
        let archiveQueue: TransferQueue
        weak var commandWindow: NSWindow?
        var archiveOpenRevision = 0
        var opened: [URL] = []
        var extracted: [URL] = []
        var stop: (() -> Void)?
        var receivedStop: ((() -> Void) -> Void)?
        var retries: [URL] = []

        init(_ services: BrowserServices, window: NSWindow? = nil) {
            self.archiveQueue = services.transfers
            commandWindow = window
        }

        func showOpening(_ archive: URL?, stop: (() -> Void)?) {
            self.stop = stop
            if let stop { receivedStop?(stop) }
        }
        func showArchiveCopy(_ folder: URL) { opened.append(folder) }
        func extractArchive(_ archive: URL) { extracted.append(archive) }
        func browseArchive(_ archive: URL) { retries.append(archive) }
    }

    private func largeArchive(_: URL) async -> Archiver.Inspection {
        .init(entries: 1, bytes: 3 << 30, complete: true)
    }

    @Test(arguments: [false, true])
    func extractRequiresTheRequestThatWasConfirmed(replaced: Bool) async throws {
        let tree = try TestTree("file.tar")
        let env = try IndependentEnvironment()
        let window = BrowserWindowController(location: tree.root, services: env.services)
        defer { window.close(); withExtendedLifetime(env) {} }
        let pane = Pane(env.services, window: window.window)
        let archive = tree.url("file.tar")
        let task = ArchiveOpening.open(archive, copy: (tree.url("cache/contents"), false), from: pane,
                                       inspect: largeArchive) { _, _, _, reply in
            if replaced { pane.archiveOpenRevision += 1 }
            reply(.alertSecondButtonReturn)
        }
        await task?.value
        #expect(pane.extracted == (replaced ? [] : [archive]))
        #expect(env.services.transfers.jobs.isEmpty)
        #expect(tree.snapshot() == ["file.tar"])
    }

    @Test func recheckingOnePanesAnswerKeepsAnotherPanesRequest() async throws {
        let tree = try TestTree("file.tar")
        let env = try IndependentEnvironment()
        let window = BrowserWindowController(location: tree.root, services: env.services)
        defer { window.close(); withExtendedLifetime(env) {} }
        let first = Pane(env.services, window: window.window), second = Pane(env.services, window: window.window)
        let archive = tree.url("file.tar"), folder = tree.url("cache/contents")
        var prompts = 0
        let opening = ArchiveOpening.open(archive, copy: (folder, false), from: first, inspect: largeArchive) { _, _, _, reply in
            prompts += 1
            if prompts == 1 { first.archiveOpenRevision += 1 }
            reply(.alertSecondButtonReturn)
        }
        #expect(ArchiveOpening.open(archive, copy: (folder, false), from: second) == nil)
        await opening?.value
        #expect(prompts == 2 && first.extracted.isEmpty && second.extracted == [archive])
        #expect(env.services.transfers.jobs.isEmpty)
    }

    @Test func inspectingAnArchiveDoesNotKeepItsPaneAlive() async throws {
        let tree = try TestTree("file.tar")
        let env = try IndependentEnvironment()
        let gate = PreviewReadGate<Archiver.Inspection>()
        var pane: Pane? = Pane(env.services)
        let released = { [weak pane] in pane == nil }
        let pending = ArchiveOpening.open(tree.url("file.tar"), copy: (tree.url("cache/contents"), false),
                                          from: try #require(pane), inspect: { _ in (try? await gate.read()) ?? .init() })
        let request = try #require(pending)
        await gate.waitUntilStarted()
        pane = nil
        #expect(released())
        gate.finish(.success(.init()))
        await request.value
        #expect(env.services.transfers.jobs.isEmpty)
        #expect(tree.snapshot() == ["file.tar"])
    }

    @Test func stoppingOneOfTwoPanesPreservesTheOtherPanesBrowse() async throws {
        let tree = try TestTree()
        let archive = tree.url("archive.tar")
        try Data(ContainerTests.tarFile("inside.txt", "contents") + [UInt8](repeating: 0, count: 1024)).write(to: archive)
        let folder = try #require(ArchiveCache.folder(for: archive))
        defer { ArchiveCache.remove(folder.deletingLastPathComponent()) }
        let env = try IndependentEnvironment()
        let first = Pane(env.services), second = Pane(env.services)
        first.receivedStop = { stop in stop(); stop() }
        let opening = try #require(ArchiveOpening.open(archive, copy: (folder, false), from: first))
        #expect(ArchiveOpening.open(archive, copy: (folder, false), from: second) == nil)
        await opening.value
        let job = try #require(env.services.transfers.jobs.first as? ArchiveJob)
        await job.finished()
        #expect(env.services.transfers.jobs.count == 1 && job.state == .finished)
        #expect(first.opened.isEmpty && second.opened == [folder])
        #expect(first.stop == nil && second.stop == nil)
        #expect(first.retries.isEmpty && second.retries.isEmpty)
    }
    @Test func aNewCallerCanRetryOnceTheCancelledWriterFinishes() async throws {
        let tree = try TestTree()
        let archive = tree.url("archive.tar")
        try Data(ContainerTests.tarFile("inside.txt", "contents") + [UInt8](repeating: 0, count: 1024)).write(to: archive)
        let folder = try #require(ArchiveCache.folder(for: archive))
        defer { ArchiveCache.remove(folder.deletingLastPathComponent()) }
        let env = try IndependentEnvironment()
        let first = Pane(env.services), second = Pane(env.services)
        first.receivedStop = { stop in
            stop()
            #expect(ArchiveOpening.open(archive, copy: (folder, false), from: second) == nil)
        }
        let opening = try #require(ArchiveOpening.open(archive, copy: (folder, false), from: first))
        await opening.value
        let job = try #require(env.services.transfers.jobs.first as? ArchiveJob)
        await job.finished()
        #expect(job.state == .cancelled)
        #expect(first.retries.isEmpty && second.retries == [archive])
        #expect(first.opened.isEmpty && second.opened.isEmpty)
    }

}
