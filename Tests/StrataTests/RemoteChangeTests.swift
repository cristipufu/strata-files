import AppKit
import Synchronization
import Testing
@testable import Strata
@testable import StrataConnections
@testable import StrataFiles
@testable import StrataModel
@testable import StrataQueue

@Suite(.serialized) @MainActor struct RemoteChangeTests {
    /// FTP's synchronous callbacks run on owned threads. A timeout turns a missing request into a test failure.
    private nonisolated final class Reply: Sendable {
        private let arrived = DispatchSemaphore(value: 0)
        private let proceed = DispatchSemaphore(value: 0)

        func hold() throws {
            arrived.signal()
            guard proceed.wait(timeout: .now() + 30) == .success else { throw POSIXError(.ETIMEDOUT) }
        }

        func wait() async throws {
            try await TestWork.run { [self] in
                guard arrived.wait(timeout: .now() + 10) == .success else { throw POSIXError(.ETIMEDOUT) }
            }
        }

        func release() { proceed.signal() }
    }

    @MainActor private final class Fixture {
        let volume: FTPVolume
        let windows: RecordingWindows
        let environment: IndependentEnvironment
        let top: URL
        let owner: BrowserWindowController
        var services: BrowserServices { environment.services }
        var browser: BrowserViewController { owner.browser }
        var queue: TransferQueue { services.transfers }
        var target: URL { top.appending(path: "draft", directoryHint: .isDirectory) }
        var sibling: URL { top.appending(path: "drafts", directoryHint: .isDirectory) }

        init(beforeWrite: @escaping @Sendable (FTPMutation) throws -> Void = { _ in },
             beforeList: @escaping @Sendable (String, FTPVolume) throws -> Void = { _, _ in }) async throws {
            _ = NSApplication.shared
            let server = try RemoteServer.ftpProfile(address: "fixture.invalid", protection: .explicit, name: "Studio FTP", start: "/", editing: nil)
            let volume = FTPVolume(overwrites: false, entries: [
                "/": .directory, "/draft": .directory, "/draft/a": .file(Data()), "/draft/b": .file(Data()),
                "/drafts": .directory, "/drafts/a": .file(Data("keep".utf8)), "/draft.txt": .file(Data("keep".utf8)),
            ])
            let backend = try volume.backend(server: server, beforeWrite: beforeWrite, beforeList: { try beforeList($0, volume) })
            let windows = RecordingWindows()
            let environment = try IndependentEnvironment(windows: windows.boundary, connector: RemoteConnector { requested, _ in
                guard requested == server else { throw RemoteError.unknownServer }
                return backend
            })
            let services = environment.services
            try services.remote.servers.save(server)
            let top = try services.remote.copies.prepare(server)
            await services.remote.files.refresh(top)
            self.volume = volume
            self.windows = windows
            self.environment = environment
            self.top = top
            owner = try windows.open(top, services: services)
            await browser.directoryReads.task?.value
            browser.select([target])
            try #require(browser.isOnServer && browser.selectedURLs.map(\.fileViewKey) == [target.fileViewKey])
        }

        func selectedColumn() async throws -> ColumnPane {
            browser.setMode(.columns, remember: false)
            browser.select([target])
            let scroll = try #require(browser.columns.view as? NSScrollView)
            let column = try #require(scroll.documentView?.subviews.compactMap { $0 as? ColumnPane }
                .first { $0.folder.fileViewKey == target.fileViewKey })
            await column.directoryReads.task?.value
            let file = target.appending(path: "a")
            column.select([file], scroll: false)
            try #require(browser.selectedURLs.map(\.fileViewKey) == [file.fileViewKey] && browser.targetDirectory?.fileViewKey == target.fileViewKey)
            return column
        }

        func confirmation(in browser: BrowserViewController) throws -> RecordingWindows.Alert {
            let count = windows.alerts.count
            browser.moveToTrash(nil)
            try #require(windows.alerts.count == count + 1)
            return try #require(windows.alerts.last)
        }

        func startDelete() throws -> RemoteChangeJob {
            try confirmation(in: browser).answer(.alertFirstButtonReturn)
            return try #require(queue.jobs.last as? RemoteChangeJob)
        }

        func expectNeighborsIntact() {
            let items = volume.contents.withLock { $0 }
            #expect(items["/drafts/a"] == .file(Data("keep".utf8)))
            #expect(items["/draft.txt"] == .file(Data("keep".utf8)))
        }
    }

    @Test func aBatchCheckBelongsToItsSelectionUntilTheUserConfirms() async throws {
        let fixture = try await Fixture()
        defer { fixture.windows.detach() }
        let browser = fixture.browser
        let chosen = [fixture.target, fixture.top.appending(path: "draft.txt")]
        browser.select(chosen)
        browser.moveToTrash(nil)
        let first = try #require(browser.commandWork)
        #expect(browser.serverCommands.isCheckingDeletion && browser.footer.showsProgress)
        #expect(!browser.validateMenuItem(StrataCommand.deleteImmediately.menuItem()))
        #expect(fixture.queue.jobs.isEmpty && fixture.windows.alerts.isEmpty)
        browser.select([fixture.sibling])
        #expect(first.isCancelled && !browser.serverCommands.isCheckingDeletion)

        browser.select(chosen)
        browser.deleteImmediately(nil)
        let cancelled = try #require(browser.commandWork)
        cancelled.cancel()
        await first.value
        await cancelled.value
        #expect(!browser.serverCommands.isCheckingDeletion && !browser.footer.showsProgress)
        #expect(fixture.windows.alerts.isEmpty && fixture.queue.jobs.isEmpty)

        browser.moveToTrash(nil)
        browser.deleteImmediately(nil)
        await browser.commandWork?.value
        try #require(fixture.windows.alerts.count == 1 && fixture.queue.jobs.isEmpty)
        let confirmation = try #require(fixture.windows.alerts.first)
        confirmation.answer(.alertFirstButtonReturn)
        let job = try #require(fixture.queue.jobs.first as? RemoteChangeJob)
        await job.finished()
        #expect(job.state == .finished && job.snapshot.confirmed == 4 && job.snapshot.total == 4)
        let items = fixture.volume.contents.withLock { $0 }
        #expect(items["/draft"] == nil && items["/draft.txt"] == nil)
        #expect(items["/drafts/a"] == .file(Data("keep".utf8)))
    }

    @Test func aBatchCheckCannotOfferDeletionOnAnEditedServer() async throws {
        let fixture = try await Fixture()
        defer { fixture.windows.detach() }
        let remote = fixture.services.remote
        var changed = try #require(remote.copies.server(containing: fixture.top)?.server)
        fixture.browser.select([fixture.target, fixture.sibling])
        fixture.browser.moveToTrash(nil)
        let pending = try #require(fixture.browser.commandWork)
        changed.name = "Replacement"
        try remote.servers.save(changed)
        await pending.value
        #expect(fixture.windows.alerts.isEmpty && fixture.queue.jobs.isEmpty)
        #expect(!fixture.browser.serverCommands.isCheckingDeletion)
        fixture.expectNeighborsIntact()
    }

    @Test func oneConfirmationOwnsTheTreeThroughRefreshAndInvalidatesEarlierApprovals() async throws {
        let second = Reply(), listing = Reply()
        defer { second.release(); listing.release() }
        let fixture = try await Fixture(beforeWrite: { operation in
            if case .delete("/draft/b") = operation { try second.hold() }
        }, beforeList: { path, volume in
            if path == "/", volume.contents.withLock({ $0["/draft"] == nil }) { try listing.hold() }
        })
        defer { fixture.windows.detach() }
        let browser = fixture.browser, queue = fixture.queue
        let other = try fixture.windows.open(fixture.top, services: fixture.services).browser
        await other.directoryReads.task?.value
        other.select([fixture.target])
        let earlier = try fixture.confirmation(in: other)
        let job = try fixture.startDelete()
        #expect(queue.hasActiveJobs && job.snapshot.phase == .checking)
        #expect(browser.footer.showsProgress && browser.footer.details.contains("draft"))
        #expect(job.fractionCompleted == nil && !job.canRetry)
        try await second.wait()
        job.sample(0)
        #expect(job.snapshot.confirmed == 1 && job.snapshot.total == 3)
        #expect(job.fractionCompleted == 1.0 / 3)
        #expect(browser.footer.fraction == job.fractionCompleted)
        #expect(fixture.owner.paletteCommand(.moveToTrash) == nil)
        #expect(!other.validateMenuItem(StrataCommand.deleteImmediately.menuItem()))
        #expect(!browser.serverCommands.canStart(.init(items: [fixture.target.appending(path: "b")])))
        #expect(!browser.serverCommands.canStart(.init(creatingIn: fixture.target)))
        #expect(browser.serverCommands.canStart(.init(items: [fixture.sibling])))
        #expect(browser.serverCommands.canStart(.init(creatingIn: fixture.top)))
        second.release()
        try await listing.wait()
        job.sample(1)
        #expect(job.snapshot.phase == .refreshing && job.snapshot.confirmed == 3)
        #expect(!job.canCancel && job.fractionCompleted == nil && queue.overallProgress == 1)
        #expect(browser.footer.details.contains(String(localized: "Refreshing folder…")))
        #expect(!browser.validateMenuItem(StrataCommand.moveToTrash.menuItem()))
        fixture.volume.contents.withLock {
            $0["/draft"] = .directory
            $0["/draft/new"] = .file(Data("replacement".utf8))
        }
        browser.moveToTrash(nil)
        other.deleteImmediately(nil)
        #expect(fixture.windows.alerts.count == 2 && queue.jobs.count == 1)
        listing.release()
        await job.finished()
        await browser.directoryReads.task?.value
        await other.directoryReads.task?.value
        #expect(job.state == .finished && !queue.hasActiveJobs && !browser.footer.showsProgress)
        #expect(browser.selectedURLs.isEmpty && other.selectedURLs.isEmpty)
        other.select([fixture.target])
        earlier.answer(.alertFirstButtonReturn)
        await other.commandWork?.value
        #expect(queue.jobs.count == 1 && other.validateMenuItem(StrataCommand.moveToTrash.menuItem()))
        #expect(fixture.volume.contents.withLock { $0["/draft/new"] } == .file(Data("replacement".utf8)))
        fixture.expectNeighborsIntact()
    }

    @Test func refusalCountsOnlyAcknowledgedFilesAndInvalidatesTheSurvivingTree() async throws {
        let fixture = try await Fixture(beforeWrite: { operation in
            if case .delete("/draft/b") = operation { throw FTPReplyError(code: 550, detail: "Permission denied for b.") }
        })
        defer { fixture.windows.detach() }
        let files = fixture.services.remote.files
        await files.refresh(fixture.target)
        let child = fixture.target.appending(path: "a")
        try #require(FileManager.default.fileExists(atPath: child.path))
        let job = try fixture.startDelete()
        await job.finished()
        #expect(job.state == .failed && job.snapshot.confirmed == 1 && job.snapshot.total == 3)
        #expect(job.statusText.contains("Permission denied for b.") && !job.canRetry)
        #expect(job.statusText.contains(String(localized: "\(1) deleted", comment: "plural")))
        await files.refresh(fixture.target)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.target.path) == ["b"])
        fixture.expectNeighborsIntact()
    }

    @Test func aFailedRefreshBlocksAnotherWriteUntilTheFolderCanBeRead() async throws {
        let offline = Mutex(true)
        let fixture = try await Fixture(beforeList: { path, volume in
            if path == "/", offline.withLock({ $0 }), volume.contents.withLock({ $0["/draft"] == nil }) {
                throw POSIXError(.ETIMEDOUT)
            }
        })
        defer { fixture.windows.detach() }
        let job = try fixture.startDelete()
        await job.finished()
        await fixture.browser.directoryReads.task?.value
        #expect(job.snapshot.confirmed == 3 && job.onlyRefreshFailed)
        #expect(fixture.browser.footer.details == String(localized: "Listing incomplete"))
        #expect(job.state == .failed && !job.canRetry)
        #expect(job.statusText.contains(String(localized: "The server confirmed the change. Reload the folder to see the result.")))
        fixture.browser.select([fixture.target])
        #expect(!fixture.browser.validateMenuItem(StrataCommand.moveToTrash.menuItem()))
        fixture.browser.moveToTrash(nil)
        #expect(fixture.windows.alerts.count == 1)
        offline.withLock { $0 = false }
        fixture.browser.reloadFolder(nil)
        await fixture.browser.directoryReads.task?.value
        #expect(!fixture.services.remote.files.needsReload([fixture.target]))
        #expect(!FileManager.default.fileExists(atPath: fixture.target.path))
        fixture.expectNeighborsIntact()
    }

    @Test func stoppingWhileFTPChecksTheFolderLeavesEveryEntryIntact() async throws {
        let listing = Reply()
        defer { listing.release() }
        let fixture = try await Fixture(beforeList: { path, _ in
            if path == "/draft" { try listing.hold() }
        })
        defer { fixture.windows.detach() }
        let job = try fixture.startDelete()
        try await listing.wait()
        job.sample(0)
        #expect(job.snapshot.phase == .checking && job.snapshot.total == nil && job.canCancel)
        job.cancel()
        listing.release()
        await job.finished()
        #expect(job.state == .cancelled && job.snapshot.confirmed == 0)
        let entries = fixture.volume.contents.withLock { $0 }
        #expect(entries["/draft/a"] == .file(Data()) && entries["/draft/b"] == .file(Data()))
        fixture.expectNeighborsIntact()
    }

    @Test func stoppingWaitsForTheOutstandingReplyAndSendsNoMoreDeletes() async throws {
        let sent = Reply()
        defer { sent.release() }
        let fixture = try await Fixture(beforeWrite: { operation in
            if case .delete("/draft/a") = operation { try sent.hold() }
        })
        defer { fixture.windows.detach() }
        let job = try fixture.startDelete()
        try await sent.wait()
        job.cancel()
        #expect(!job.canCancel && job.state.isActive && job.snapshot.stopRequested)
        sent.release()
        await job.finished()
        #expect(job.state == .cancelled && job.snapshot.confirmed == 1 && !job.canRetry)
        let contents = fixture.volume.contents.withLock { $0 }
        #expect(contents["/draft/a"] == nil && contents["/draft/b"] == .file(Data()) && contents["/draft"] == .directory)
        fixture.expectNeighborsIntact()
    }

    @Test(arguments: [false, true])
    func creatingOnceSurvivesNavigationWithoutStartingARenameInTheNextVisit(folder: Bool) async throws {
        let request = Reply()
        defer { request.release() }
        let fixture = try await Fixture(beforeWrite: { operation in
            switch operation {
            case .mkdir where folder: try request.hold()
            case .store(let path, _) where !folder && path.hasSuffix("/upload"): try request.hold()
            default: break
            }
        })
        defer { fixture.windows.detach() }
        let browser = fixture.browser
        func create() { if folder { browser.newFolder(nil) } else { browser.newFile(nil) } }
        create()
        let job = try #require(fixture.queue.jobs.first as? RemoteChangeJob)
        try await request.wait()
        job.sample(0)
        #expect(job.kind == (folder ? .newFolder : .newFile) && job.snapshot.phase == .changing)
        #expect(browser.footer.showsProgress && !browser.validateMenuItem(StrataCommand.newFile.menuItem()))
        create()
        #expect(fixture.queue.jobs.count == 1)
        browser.load(fixture.sibling)
        await browser.directoryReads.task?.value
        #expect(!browser.footer.showsProgress && fixture.queue.hasActiveJobs)
        browser.load(fixture.top)
        await browser.directoryReads.task?.value
        browser.select([fixture.sibling])
        request.release()
        await job.finished()
        await browser.directoryReads.task?.value
        #expect(job.state == .finished && job.snapshot.confirmed == 1)
        #expect(browser.selectedURLs.map(\.fileViewKey) == [fixture.sibling.fileViewKey] && !browser.isEditingText)
        let made = try #require(job.createdItems.first)
        #expect(FileManager.default.fileExists(atPath: made.path))
        fixture.expectNeighborsIntact()
    }

    @Test func stoppingOnSubmissionNeverStartsBackendWorkOrReplaysTheRequest() async throws {
        let fixture = try await Fixture()
        defer { fixture.windows.detach() }
        let job = try fixture.startDelete()
        job.cancel()
        await job.finished()
        #expect(job.state == .cancelled && job.snapshot.confirmed == 0 && job.scope == nil)
        #expect(!fixture.queue.add(job))
        #expect(fixture.volume.contents.withLock { $0["/draft/a"] } != nil)
        #expect(fixture.volume.contents.withLock { $0["/draft/b"] } != nil)
    }

    @Test func multipleRootsReportOnlyTheTotalKnownAndCountNestedSelectionsOnce() async throws {
        let first = Reply(), last = Reply()
        defer { first.release(); last.release() }
        let fixture = try await Fixture(beforeWrite: { operation in
            switch operation {
            case .rmdir("/draft"): try first.hold()
            case .delete("/draft.txt"): try last.hold()
            default: break
            }
        })
        defer { fixture.windows.detach() }
        let files = fixture.services.remote.files
        let targets = [fixture.target, fixture.target.appending(path: "a"), fixture.top.appending(path: "draft.txt")]
        let progress = RemoteChangeProgress()
        let task = Task { try await files.delete(targets, progress: progress) }
        try await first.wait()
        #expect(progress.snapshot.confirmed == 2 && progress.snapshot.total == nil)
        first.release()
        try await last.wait()
        #expect(progress.snapshot.confirmed == 3 && progress.snapshot.total == 4)
        last.release()
        try await task.value
        #expect(progress.snapshot.confirmed == 4)
        #expect(fixture.volume.contents.withLock { $0["/drafts/a"] } == .file(Data("keep".utf8)))
    }

    @Test func aDismissedServerDeleteCannotBeAnsweredAgain() async throws {
        let fixture = try await Fixture()
        defer { fixture.windows.detach() }
        let sheet = try fixture.confirmation(in: fixture.browser)
        sheet.answer(.alertSecondButtonReturn)
        sheet.answer(.alertFirstButtonReturn)
        for job in fixture.queue.jobs { await job.finished() }
        #expect(fixture.queue.jobs.isEmpty)
        #expect(fixture.volume.contents.withLock { $0["/draft/a"] } == .file(Data()))
        fixture.expectNeighborsIntact()
    }

    @Test func closingAPaneCancelsItsPendingUploadCheck() async throws {
        let response = Reply(), pending = Mutex(false)
        defer { response.release() }
        let fixture = try await Fixture(beforeList: { path, _ in
            if path == "/drafts", pending.withLock({ $0 }) { try response.hold() }
        })
        defer { fixture.windows.detach() }
        let local = try TestTree("a")
        pending.withLock { $0 = true }
        fixture.browser.serverCommands.copy([local.url("a")], into: fixture.sibling, move: false)
        let work = try #require(fixture.browser.commandWork)
        try await response.wait()
        fixture.browser.stopBackgroundWork()
        pending.withLock { $0 = false }
        response.release()
        await work.value
        #expect(work.isCancelled)
        #expect(fixture.queue.jobs.isEmpty && fixture.windows.alerts.isEmpty)
        fixture.expectNeighborsIntact()
    }

    enum UploadDecision: CaseIterable { case replace, dismiss, close, revisit, changeSpelling }

    @Test(arguments: UploadDecision.allCases)
    func aReplacementBelongsToOneAnswerInTheOriginalPane(_ choice: UploadDecision) async throws {
        let fixture = try await Fixture()
        defer { fixture.windows.detach() }
        let local = try TestTree("draft.txt")
        let source = local.url("draft.txt")
        try Data("new".utf8).write(to: source)
        let browser = fixture.browser
        let destination: URL
        if choice == .changeSpelling {
            fixture.volume.contents.withLock {
                $0["/Café"] = .directory
                $0["/Café/draft.txt"] = .file(Data("keep".utf8))
            }
            await fixture.services.remote.files.invalidate(fixture.top)
            await fixture.services.remote.files.refresh(fixture.top)
            destination = fixture.top.appending(path: "Café", directoryHint: .isDirectory)
        } else {
            destination = fixture.top
        }
        browser.serverCommands.copy([source], into: destination, move: false)
        await browser.commandWork?.value
        let sheet = try #require(fixture.windows.alerts.last)
        try #require(fixture.queue.jobs.isEmpty)
        switch choice {
        case .replace: break
        case .dismiss: sheet.answer(.alertThirdButtonReturn)
        case .close: browser.stopBackgroundWork()
        case .revisit:
            browser.load(fixture.sibling)
            await browser.directoryReads.task?.value
            browser.load(fixture.top)
            await browser.directoryReads.task?.value
        case .changeSpelling:
            let other = ListedEntry(name: "Cafe\u{301}", kind: .directory, size: 0, mode: 0o755, modified: nil, linkTarget: "")
            fixture.services.remote.copies.spellings.record(.init(visible: [other]), at: "/", under: fixture.top)
        }
        sheet.answer(.alertFirstButtonReturn)
        sheet.answer(.alertFirstButtonReturn)
        for job in fixture.queue.jobs { await job.finished() }
        let items = fixture.volume.contents.withLock { $0 }
        if choice == .replace {
            #expect(fixture.queue.jobs.count == 1 && fixture.queue.jobs.first?.state == .finished)
            #expect(items["/draft.txt"] == .file(Data("new".utf8)))
        } else {
            #expect(fixture.queue.jobs.allSatisfy { $0.state == .cancelled })
            if choice == .changeSpelling { #expect(items["/Café/draft.txt"] == .file(Data("keep".utf8))) }
            fixture.expectNeighborsIntact()
        }
        #expect(items["/drafts/a"] == .file(Data("keep".utf8)))
        #expect(try Data(contentsOf: source) == Data("new".utf8))
    }

    @Test func aClosedPaneReleasesItsPendingCompletionWhileTheQueueFinishes() async throws {
        let sent = Reply()
        defer { sent.release() }
        var fixture: Fixture? = try await Fixture(beforeWrite: { operation in
            if case .delete("/draft/a") = operation { try sent.hold() }
        })
        let environment = try #require(fixture?.environment)
        let job = try #require(try fixture?.startDelete())
        try await sent.wait()
        let released = { [weak browser = fixture?.browser] in browser == nil }
        autoreleasepool {
            fixture?.windows.detach()
            fixture = nil
        }
        #expect(released())
        sent.release()
        await job.finished()
        #expect(job.state == .finished && job.snapshot.confirmed == 3)
        #expect(job.onChange == nil && job.onFinish == nil && job.scope == nil)
        #expect(environment.services.transfers.jobs.first === job)
    }

    @Test func aMoveReservesBothNamesButLeavesOtherBranchesUsable() async throws {
        let sent = Reply()
        defer { sent.release() }
        let fixture = try await Fixture(beforeWrite: { operation in
            if case .rename("/draft.txt", "/drafts/draft.txt") = operation { try sent.hold() }
        })
        defer { fixture.windows.detach() }
        let source = fixture.top.appending(path: "draft.txt")
        let target = fixture.sibling.appending(path: "draft.txt")
        fixture.browser.serverCommands.copy([source], into: fixture.sibling, move: true)
        let job = try #require(fixture.queue.jobs.last as? RemoteChangeJob)
        #expect(!job.canCancel)
        try await sent.wait()
        #expect(!fixture.queue.canStart(.init(items: [source])))
        #expect(!fixture.queue.canStart(.init(items: [target])))
        #expect(!fixture.queue.canStart(.init(items: [fixture.sibling])))
        #expect(fixture.queue.canStart(.init(items: [fixture.target, fixture.sibling.appending(path: "a")])))
        #expect(fixture.queue.canStart(.init(creatingIn: fixture.sibling)))
        fixture.browser.serverCommands.rename(source, to: "other")
        #expect(fixture.queue.jobs.count == 1)
        sent.release()
        await job.finished()
        #expect(job.kind == .move && job.state == .finished && job.snapshot.confirmed == 1)
        let items = fixture.volume.contents.withLock { $0 }
        #expect(items["/draft.txt"] == nil && items["/drafts/draft.txt"] == .file(Data("keep".utf8)))
        #expect(items["/drafts/a"] == .file(Data("keep".utf8)) && items["/draft/a"] == .file(Data()))
    }

    @Test func stoppingABatchMoveCountsTheReplyAndRefreshesBothFolders() async throws {
        let sent = Reply()
        defer { sent.release() }
        let fixture = try await Fixture(beforeWrite: { operation in
            if case .rename("/draft/b", "/drafts/b") = operation { try sent.hold() }
        })
        defer { fixture.windows.detach() }
        let files = fixture.services.remote.files
        let source = fixture.target.appending(path: "b"), target = fixture.sibling.appending(path: "b")
        let next = fixture.top.appending(path: "draft.txt")
        await files.refresh(fixture.target)
        await files.refresh(fixture.sibling)
        try #require(FileManager.default.fileExists(atPath: source.path))
        fixture.browser.serverCommands.copy([source, next], into: fixture.sibling, move: true)
        let job = try #require(fixture.queue.jobs.last as? RemoteChangeJob)
        try await sent.wait()
        job.sample(0)
        #expect(job.canCancel && job.snapshot.total == 2 && job.snapshot.confirmed == 0)
        job.cancel()
        sent.release()
        await job.finished()
        #expect(job.state == .cancelled && job.snapshot.confirmed == 1 && !job.canRetry)
        let items = fixture.volume.contents.withLock { $0 }
        #expect(items["/draft/b"] == nil && items["/drafts/b"] == .file(Data()))
        #expect(items["/draft/a"] == .file(Data()) && items["/drafts/draft.txt"] == nil)
        fixture.expectNeighborsIntact()
        #expect(!FileManager.default.fileExists(atPath: source.path))
        #expect(FileManager.default.fileExists(atPath: target.path))
    }

    @Test func aDeeperColumnUpdatesItsOwnRowsBeforeAcceptingAnotherChange() async throws {
        let fixture = try await Fixture()
        defer { fixture.windows.detach() }
        let browser = fixture.browser
        let column = try await fixture.selectedColumn()
        let file = fixture.target.appending(path: "a")
        let job = try fixture.startDelete()
        await job.finished()
        await column.directoryReads.task?.value
        #expect(job.state == .finished && job.snapshot.confirmed == 1)
        #expect(column.entries.map(\.name) == ["b"])
        #expect(browser.targetDirectory?.fileViewKey == fixture.target.fileViewKey && browser.selectedURLs.isEmpty)
        #expect(browser.serverCommands.canStart(.init(items: [file])))
        browser.newFolder(nil)
        await browser.commandWork?.value
        await column.directoryReads.task?.value
        #expect(fixture.volume.contents.withLock { $0["/draft/untitled folder"] } == .directory)
        #expect(browser.serverCommands.canStart(.init(creatingIn: fixture.target)))
        fixture.expectNeighborsIntact()
    }

    @Test func reloadingAFailedColumnRefreshDoesNotRepeatTheWrite() async throws {
        let offline = Mutex(true)
        let fixture = try await Fixture(beforeList: { path, volume in
            if path == "/draft", offline.withLock({ $0 }), volume.contents.withLock({ $0["/draft/a"] == nil }) {
                throw POSIXError(.ETIMEDOUT)
            }
        })
        defer { fixture.windows.detach() }
        let column = try await fixture.selectedColumn()
        let job = try fixture.startDelete()
        await job.finished()
        await column.directoryReads.task?.value
        #expect(job.onlyRefreshFailed && job.snapshot.confirmed == 1)
        #expect(!fixture.browser.serverCommands.canStart(.init(creatingIn: fixture.target)))
        offline.withLock { $0 = false }
        // A later file event can repair the displayed rows even if Reload targeted the wrong column.
        let parentRead = fixture.browser.directoryReads.generation
        let failedRead = column.directoryReads.generation
        fixture.browser.reloadFolder(nil)
        #expect(column.directoryReads.generation > failedRead)
        #expect(fixture.browser.directoryReads.generation == parentRead)
        await fixture.browser.directoryReads.task?.value
        await column.directoryReads.task?.value
        #expect(column.entries.map(\.name) == ["b"])
        #expect(fixture.browser.serverCommands.canStart(.init(creatingIn: fixture.target)))
        #expect(fixture.queue.jobs.count == 1 && fixture.browser.selectedURLs.isEmpty)
        fixture.expectNeighborsIntact()
    }

    @Test func aHiddenTabCatchesUpWithoutChangingTheNewlyFocusedTab() async throws {
        let request = Reply()
        defer { request.release() }
        let fixture = try await Fixture(beforeWrite: { operation in
            if case .rmdir("/draft") = operation { try request.hold() }
        })
        defer { fixture.windows.detach() }
        let owner = fixture.owner, source = owner.pane
        // The local copy's watcher can independently refresh the tab before the server job finishes.
        // Leave the old listing in place so only the job and showing the tab can refresh it.
        source.browser.watching.stop()
        let job = try fixture.startDelete()
        try await request.wait()
        let other = try #require(owner.openPaneTab(at: fixture.sibling))
        await other.browser.directoryReads.task?.value
        let neighbor = fixture.sibling.appending(path: "a")
        other.browser.select([neighbor])
        let visit = other.browser.navigationRevision
        let reads = source.browser.directoryReads.generation
        request.release()
        await job.finished()
        #expect(job.state == .finished && owner.pane === other)
        #expect(source.browser.directoryReads.generation == reads)
        #expect(source.browser.node(for: fixture.target) != nil)
        #expect(!source.browser.serverCommands.canStart(.init(items: [fixture.target])))
        #expect(other.browser.selectedURLs.map(\.fileViewKey) == [neighbor.fileViewKey] && other.browser.navigationRevision == visit)
        #expect(!other.browser.footer.showsProgress && source.browser.selectedURLs.isEmpty)
        try #require(owner.showTab(source))
        await source.browser.directoryReads.task?.value
        #expect(source.browser.node(for: fixture.target) == nil)
        #expect(source.browser.node(for: fixture.sibling) != nil)
        #expect(source.browser.serverCommands.canStart(.init(items: [fixture.target])))
        fixture.expectNeighborsIntact()
    }

    @Test func changingTheServerWhileConfirmingInvalidatesThePrompt() async throws {
        let fixture = try await Fixture()
        defer { fixture.windows.detach() }
        let remote = fixture.services.remote
        let confirmation = try fixture.confirmation(in: fixture.browser)
        var changed = try #require(remote.copies.server(containing: fixture.top)?.server)
        changed.name = "Replacement"
        try remote.servers.save(changed)
        confirmation.answer(.alertFirstButtonReturn)
        #expect(fixture.queue.jobs.isEmpty)
        #expect(fixture.volume.contents.withLock { $0["/draft/a"] } != nil)
        fixture.expectNeighborsIntact()
    }

    @Test func changingTheServerBeforeExecutionDoesNotRedirectAnApprovedDelete() async throws {
        let fixture = try await Fixture()
        defer { fixture.windows.detach() }
        let remote = fixture.services.remote
        var changed = try #require(remote.copies.server(containing: fixture.top)?.server)
        let job = try fixture.startDelete()
        changed.name = "Replacement"
        try remote.servers.save(changed)
        await job.finished()
        #expect(job.state == .cancelled && job.snapshot.confirmed == 0)
        #expect(fixture.volume.contents.withLock { $0["/draft/a"] } != nil)
        #expect(fixture.volume.contents.withLock { $0["/draft/b"] } != nil)
        fixture.expectNeighborsIntact()
    }
}
