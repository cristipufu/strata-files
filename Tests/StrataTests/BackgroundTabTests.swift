import AppKit
import Synchronization
import Testing
@testable import Strata
@testable import StrataArchives
@testable import StrataConnections
@testable import StrataFiles
@testable import StrataModel
@testable import StrataQueue

/// A tab in the background keeps working: its reads land and it goes where it is sent. It never changes the window's
/// chrome, never presents anything and never decides anything about files; what it missed it catches up on once shown.
@MainActor struct BackgroundTabTests {
    private static let files = ["a/", "a/one.txt", "b/", "b/two.txt", "c/", "home/", "la -> a"]

    @MainActor private final class Fixture {
        let tree: TestTree
        let windows = RecordingWindows()
        let environment: IndependentEnvironment
        let controller: BrowserWindowController
        var services: BrowserServices { environment.services }

        init(_ files: [String] = BackgroundTabTests.files, at folder: String = "a", secondPane: String? = nil,
             reads: ((TestTree) -> DirectoryReader)? = nil) throws {
            tree = try TestTree(files)
            environment = try IndependentEnvironment(directories: reads?(tree), windows: windows.boundary,
                                                     homeFolder: tree.url("home"))
            _ = NSApplication.shared
            controller = BrowserWindowController(location: tree.url(folder), secondPane: secondPane.map(tree.url),
                                                 services: environment.services)
            controller.split.splitView.autosaveName = nil
            controller.window?.setFrameAutosaveName("")
        }

        func url(_ path: String) -> URL { tree.url(path) }

        func loaded() async {
            for pane in controller.allPanes { await pane.browser.directoryReads.task?.value }
        }

        /// The browser a file command sent to the window reaches: the first one up the responder chain.
        var commandTarget: BrowserViewController? {
            var responder = controller.window?.firstResponder
            while let current = responder {
                if let browser = current as? BrowserViewController { return browser }
                responder = current.nextResponder
            }
            return nil
        }

        func close() {
            for alert in windows.alerts { alert.answer(.cancel) }
            windows.alerts.removeAll()
            controller.allPanes.forEach { $0.stopBackgroundWork() }
            controller.window?.contentViewController = nil
            controller.close()
        }
    }

    private func until(_ condition: () -> Bool) async throws {
        var turns = 0
        while !condition() {
            turns += 1
            try #require(turns < 2_000, "What was waited for never came.")
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    /// Whether `pane` is at the folder `url`, however its path is spelled.
    private func shows(_ pane: Pane, _ url: URL) -> Bool {
        guard case .folder(let folder) = pane.destination else { return false }
        return PathSpelling.short(folder) == PathSpelling.short(url)
    }

    private func columnPanes(in view: NSView) -> [ColumnPane] {
        view.subviews.flatMap { child in (child as? ColumnPane).map { [$0] } ?? columnPanes(in: child) }
    }

    private func entry(_ url: URL) async throws -> FileEntry {
        try #require(await FileEntry.read(url))
    }

    /// A reader whose reads wait for the test, where the link `la` lists as the folder `a` it leads to.
    private static func heldReads(_ reads: ControlledDirectoryReads) -> (TestTree) -> DirectoryReader {
        { tree in
            let held = reads.reader, target = tree.url("a")
            return DirectoryReader(listing: { folder, hidden, applications in
                let listing = try await held.read(folder, hidden, applications)
                guard folder.lastPathComponent == "la" else { return listing }
                return Listing(folder: target, entries: listing.entries)
            })
        }
    }

    // MARK: - Reads and navigation

    @Test(arguments: [true, false])
    func aReadLandingInTheBackgroundSettlesItsTabOnly(hiddenFirst: Bool) async throws {
        let reads = ControlledDirectoryReads()
        let fixture = try Fixture(at: "b", reads: Self.heldReads(reads))
        defer { reads.stop(); fixture.close() }
        let controller = fixture.controller
        controller.split.inspectorItem.isCollapsed = false
        let shown = controller.pane
        let shownRead = try await reads.request(for: fixture.url("b"))
        let hidden = try #require(controller.openPaneTab(at: fixture.url("la")))
        let hiddenRead = try await reads.request(for: fixture.url("la"))
        #expect(controller.showTab(shown))
        let one = try await entry(fixture.url("a/one.txt")), two = try await entry(fixture.url("b/two.txt"))
        let shownTask = shown.browser.directoryReads.task, hiddenTask = hidden.browser.directoryReads.task
        if hiddenFirst {
            hiddenRead.finish(.success([one]))
            await hiddenTask?.value
            shownRead.finish(.success([two]))
            await shownTask?.value
        } else {
            shownRead.finish(.success([two]))
            await shownTask?.value
            hiddenRead.finish(.success([one]))
            await hiddenTask?.value
        }
        await shown.folderEntryRead?.value
        let title = controller.window?.title, path = controller.pathBar.url
        let inspected = controller.split.inspector.shownURLs, status = controller.split.status.text

        #expect(hidden.browser.topLevelEntries.map(\.name) == ["one.txt"])
        #expect(shows(hidden, fixture.url("a")) && PathSpelling.short(hidden.location) == PathSpelling.short(fixture.url("a")))
        // Its tab in the strip names the folder the link led to.
        #expect(controller.sides[0].container.strip.items.map(\.title) == ["b", "a"])
        #expect(controller.pane === shown && controller.panes.map(ObjectIdentifier.init) == [ObjectIdentifier(shown)])
        #expect(title == "b" && path.map(PathSpelling.short) == PathSpelling.short(fixture.url("b")))
        #expect(inspected.map(PathSpelling.short) == [PathSpelling.short(fixture.url("b"))] && !status.isEmpty)
        // The hidden tab's own folder entry and a change of its disk's free space say nothing in the window.
        await hidden.folderEntryRead?.value
        controller.browserStatusDidChange(hidden.browser)
        #expect(controller.window?.title == title && controller.pathBar.url == path)
        #expect(controller.split.inspector.shownURLs == inspected && controller.split.status.text == status)
        #expect(fixture.tree.snapshot() == Self.files)
    }

    @Test func aFolderStillStreamingWhenHiddenIsCompleteOnReturn() async throws {
        let files = Self.files + ["s/", "s/c.txt", "s/a.txt", "s/b.txt"]
        let batches = ControlledDirectoryBatches()
        let fixture = try Fixture(files, at: "b", reads: { _ in batches.reader })
        defer { batches.stop(); fixture.close() }
        let controller = fixture.controller
        var started = batches.started.makeAsyncIterator()
        let shown = controller.pane
        try #require(await started.next() == 0)
        try await batches.requests[0].send([try await entry(fixture.url("b/two.txt"))], complete: true)
        batches.requests[0].finish()
        await shown.browser.directoryReads.task?.value
        let streaming = try #require(controller.openPaneTab(at: fixture.url("s")))
        let task = try #require(streaming.browser.directoryReads.task)
        try #require(await started.next() == 1)
        try await batches.requests[1].send([try await entry(fixture.url("s/c.txt"))])
        #expect(controller.showTab(shown))
        try await batches.requests[1].send([try await entry(fixture.url("s/a.txt")), try await entry(fixture.url("s/b.txt"))],
                                           complete: true)
        batches.requests[1].finish()
        await task.value
        #expect(controller.showTab(streaming))
        #expect(streaming.browser.visibleRows.map(\.entry.name) == ["a.txt", "b.txt", "c.txt"])
        #expect(streaming.browser.loadError == nil)
        #expect(fixture.tree.snapshot() == files.sorted())
    }

    @Test func navigationAskedByABackgroundTabStaysInThatTab() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let controller = fixture.controller
        await fixture.loaded()
        let hidden = controller.pane
        let shown = try #require(controller.openPaneTab(at: fixture.url("b")))
        await fixture.loaded()
        let title = controller.window?.title

        controller.browser(hidden.browser, navigateTo: fixture.url("c"))
        #expect(shows(hidden, fixture.url("c")))
        #expect(controller.pane === shown && shows(shown, fixture.url("b")))
        controller.browser(hidden.browser, reveal: fixture.url("b/two.txt"))
        await hidden.browser.directoryReads.task?.value
        #expect(shows(hidden, fixture.url("b")))
        #expect(hidden.browser.selectedURLs == [fixture.url("b/two.txt")])
        #expect(controller.pane === shown && controller.sides[0].pane === shown && controller.window?.title == title)
        #expect(fixture.tree.snapshot() == Self.files)
    }

    /// Also once the shown tab has moved to the other side, where the other pane is the tab its side showed next.
    @Test(arguments: [false, true])
    func commandsGetExactlyTheShownTabsSelection(moved: Bool) async throws {
        let fixture = try Fixture(secondPane: "c")
        defer { fixture.tree.removeFromTrash(history: fixture.services.transfers.history); fixture.close() }
        let controller = fixture.controller
        await fixture.loaded()
        let hidden = controller.pane, right = controller.sides[1].pane
        hidden.browser.select([fixture.url("a/one.txt")])
        let other = try moved ? #require(controller.openPaneTab(at: fixture.url("c"), inSide: 0)) : right
        let shown = try #require(controller.openPaneTab(at: fixture.url("b"), inSide: 0))
        await fixture.loaded()
        shown.browser.select([fixture.url("b/two.txt")])
        if moved { #expect(controller.moveTab(shown, toSide: 1)) }
        // The background tab comes before the other pane among all tabs: a command that took any tab would find it.
        let order = moved ? [hidden, other, right, shown] : [hidden, shown, right]
        try #require(controller.allPanes.map(ObjectIdentifier.init) == order.map(ObjectIdentifier.init))
        try #require(controller.pane === shown && controller.panes.contains { $0 === other })
        #expect(shown.browser.selectedURLs == [fixture.url("b/two.txt")])
        let target = try #require(fixture.commandTarget)
        #expect(target === shown.browser)

        target.renameSelection(nil)
        #expect(target.inlineRename.node?.entry.url == fixture.url("b/two.txt"))
        target.cancelInlineRename()
        #expect(await Deletion.plan(target.selectedURLs, copies: fixture.services.copies).candidates == [fixture.url("b/two.txt")])

        controller.copyToOtherPane(nil)
        let job = try #require(fixture.services.transfers.jobs.last)
        await job.finished()
        #expect(fixture.tree.text("c/two.txt") == "b/two.txt")

        target.moveToTrash(nil)
        await target.commandWork?.value
        #expect(fixture.tree.snapshot() == ["a/", "a/one.txt", "b/", "c/", "c/two.txt", "home/", "la -> a"])
    }

    @Test func aBackgroundTabOnAnEjectedDiskGoesHome() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let controller = fixture.controller
        await fixture.loaded()
        let hidden = controller.pane
        let shown = try #require(controller.openPaneTab(at: fixture.url("b")))
        await fixture.loaded()
        NotificationCenter.default.post(name: .volumeEjected, object: fixture.services.volumeEjector,
                                        userInfo: [VolumeEjector.volumeKey: fixture.url("a")])
        #expect(hidden.location == fixture.url("home") && shows(hidden, fixture.url("home")))
        #expect(controller.pane === shown && shows(shown, fixture.url("b")))
        await hidden.browser.directoryReads.task?.value
        #expect(fixture.tree.snapshot() == Self.files)
    }

    @Test func aBackgroundTabOnADisconnectedServerGoesHome() async throws {
        let fixture = try Fixture(reads: { _ in DirectoryReader { _, _, _ in [] } })
        defer { fixture.close() }
        let controller = fixture.controller
        await fixture.loaded()
        let shown = controller.pane
        let server = RemoteServer(id: UUID().uuidString, kind: .sftp, name: "Background", host: "background.invalid")
        try fixture.services.remote.servers.save(server)
        let top = fixture.services.remote.copies.top(of: server.id)
        let hidden = try #require(controller.openPaneTab(at: top))
        #expect(controller.showTab(shown))
        fixture.services.remote.notifications.post(name: .remoteServerDisconnected, object: fixture.services.remote.servers,
                                                   userInfo: ["serverID": server.id])
        #expect(hidden.location == fixture.url("home") && shows(hidden, fixture.url("home")))
        #expect(hidden.waiting?.server == server.id && hidden.waiting?.path == top.path)
        #expect(controller.pane === shown && shows(shown, fixture.url("a")))
        #expect(fixture.tree.snapshot() == Self.files)
    }

    // MARK: - Renames

    @Test func anInlineRenameCommitsBeforeItsTabIsHidden() async throws {
        let files = ["a/", "a/one.txt", "a/one.txt.bak", "a/on", "b/", "home/"]
        let fixture = try Fixture(files)
        defer { fixture.close() }
        let controller = fixture.controller
        await fixture.loaded()
        let first = controller.pane
        let other = try #require(controller.openPaneTab(at: fixture.url("b")))
        await fixture.loaded()
        #expect(controller.showTab(first))

        first.browser.beginRename(fixture.url("a/one.txt"))
        let field = try #require(first.browser.inlineRename.field)
        try #require(field.currentEditor() != nil)
        field.stringValue = "uno.txt"
        #expect(controller.showTab(other))
        #expect(controller.sides[0].pane === other)
        await first.browser.commandWork?.value
        #expect(fixture.tree.snapshot() == ["a/", "a/on", "a/one.txt.bak", "a/uno.txt", "b/", "home/"])

        // A name that has to be confirmed keeps its tab on show until it is answered.
        #expect(controller.showTab(first))
        await first.browser.directoryReads.task?.value
        var answer: ((String) -> Void)?
        first.browser.confirmRename = { _, _, _, commit in answer = commit }
        first.browser.beginRename(fixture.url("a/uno.txt"))
        let confirming = try #require(first.browser.inlineRename.field)
        try #require(confirming.currentEditor() != nil)
        confirming.stringValue = "uno.md"
        #expect(!controller.showTab(other))
        #expect(controller.sides[0].pane === first && answer != nil)
        #expect(fixture.tree.snapshot() == ["a/", "a/on", "a/one.txt.bak", "a/uno.txt", "b/", "home/"])
        answer?("uno.md")
        answer = nil
        await first.browser.commandWork?.value
        #expect(fixture.tree.snapshot() == ["a/", "a/on", "a/one.txt.bak", "a/uno.md", "b/", "home/"])
    }

    @Test func aRenameIsRefusedFromAViewThatIsNotOnShow() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let controller = fixture.controller
        await fixture.loaded()
        let hidden = controller.pane
        _ = try #require(controller.openPaneTab(at: fixture.url("b")))
        await fixture.loaded()
        var asked = 0
        hidden.browser.renameItem(fixture.url("a/one.txt"), to: "uno.txt") { _, name, _, commit in
            asked += 1
            commit(name)
        }
        await hidden.browser.commandWork?.value
        #expect(asked == 0 && fixture.services.transfers.history.entries.isEmpty)
        #expect(fixture.tree.snapshot() == Self.files)
    }

    @Test func aNewFoldersRenameIsCancelledWhenItsListingLandsHidden() async throws {
        let reads = ControlledDirectoryReads()
        let fixture = try Fixture(reads: { _ in reads.reader })
        defer { reads.stop(); fixture.close() }
        let controller = fixture.controller
        let tab = controller.pane
        try await reads.request(for: fixture.url("a")).finish(.success([try await entry(fixture.url("a/one.txt"))]))
        await tab.browser.directoryReads.task?.value

        tab.browser.newFolder(nil)
        let made = fixture.url("a/untitled folder")
        let refresh = try await reads.request(for: fixture.url("a"))
        let task = tab.browser.directoryReads.task
        _ = try #require(controller.openPaneTab(at: fixture.url("b")))
        refresh.finish(.success([try await entry(fixture.url("a/one.txt")), try await entry(made)]))
        await task?.value
        #expect(tab.browser.selectedURLs == [made])
        #expect(tab.browser.inlineRename.node == nil && !tab.browser.inlineRename.isEditing)
        #expect(controller.showTab(tab))
        #expect(tab.browser.inlineRename.node == nil && tab.browser.selectedURLs == [made])
        #expect(fixture.tree.snapshot() == (Self.files + ["a/untitled folder/"]).sorted())
    }

    @Test func aColumnsRenameIsCancelledWhenItsListingLandsHidden() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let controller = fixture.controller
        await fixture.loaded()
        let tab = controller.pane
        tab.browser.setMode(.columns, remember: false)
        let column = try #require(columnPanes(in: tab.browser.view).first)
        try await until { column.row(for: fixture.url("a/one.txt")) != nil }
        let made = fixture.url("a/later")
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: false)
        tab.browser.columns.renameWhenShown(made, in: fixture.url("a"))
        _ = try #require(controller.openPaneTab(at: fixture.url("b")))
        try await until { column.row(for: made).map { column.tableView.selectedRowIndexes == [$0] } == true }
        #expect(!column.tableView.subviews.contains { $0 is InlineRenameField })
        #expect(controller.showTab(tab))
        #expect(!column.tableView.subviews.contains { $0 is InlineRenameField })
        #expect(fixture.tree.snapshot() == (Self.files + ["a/later/"]).sorted())
    }

    // MARK: - Questions and decisions

    /// A server whose first listing of a folder waits for the test.
    private nonisolated final class HeldServer: RemoteBackend, @unchecked Sendable {
        private let lock = NSLock()
        private var held: CheckedContinuation<Void, Never>?
        private var listings = 0
        private var uploads: [String] = []
        var uploaded: [String] { lock.withLock { uploads } }
        var isHolding: Bool { lock.withLock { held != nil } }

        func release() {
            let waiting = lock.withLock { let current = held; held = nil; return current }
            waiting?.resume()
        }

        func home() async throws -> String { "/" }
        func list(_ path: String) async throws -> [ListedEntry] {
            let first = lock.withLock { listings += 1; return listings == 1 }
            if first { await withCheckedContinuation { continuation in lock.withLock { held = continuation } } }
            return [ListedEntry(name: "two.txt", kind: .file, size: 9, mode: 0o644, modified: nil, linkTarget: "")]
        }
        func download(_ path: String, to destination: URL, limit: Int64, progress: @escaping @Sendable (Int64) -> Void,
                      stop: StopFlag) async throws {}
        func upload(_ source: URL, to path: String, modified: Date?, progress: @escaping @Sendable (Int64) -> Void,
                    stop: StopFlag) async throws { lock.withLock { uploads.append(path) } }
        func makeFolder(_ path: String) async throws {}
        func rename(_ path: String, to newPath: String) async throws {}
        func remove(_ path: String, progress: RemoteChangeProgress) async throws {}
        func kind(of path: String) async throws -> RemoteItemKind? { .file }
        var isAlive: Bool { true }
        func close() {}
    }

    @Test(arguments: [false, true])
    func aTransfersQuestionIsStillAskedForABackgroundTab(closing: Bool) async throws {
        let tree = try TestTree(Self.files)
        let backend = HeldServer()
        let windows = RecordingWindows()
        let environment = try PreviewEnvironment(tree, windows: windows.boundary,
                                                 remoteConnector: RemoteConnector { _, _ in backend })
        _ = NSApplication.shared
        let controller = BrowserWindowController(location: tree.url("a"), services: environment.services)
        controller.split.splitView.autosaveName = nil
        controller.window?.setFrameAutosaveName("")
        defer {
            backend.release()
            for alert in windows.alerts { alert.answer(.cancel) }
            controller.allPanes.forEach { $0.stopBackgroundWork() }
            controller.window?.contentViewController = nil
            controller.close()
        }
        let server = RemoteServer(id: UUID().uuidString, kind: .sftp, name: "Held", host: "held.invalid")
        try environment.services.remote.servers.save(server)
        let folder = try environment.services.remote.copies.prepare(server)
        let first = controller.pane
        await first.browser.directoryReads.task?.value
        weak var asking: Pane?
        var work: Task<Void, Never>?
        try autoreleasepool {
            let tab = try #require(controller.openPaneTab(at: tree.url("b")))
            asking = tab
            work = tab.browser.commandWork
            tab.browser.transfer([tree.url("b/two.txt")], into: folder, move: false)
            #expect(tab.browser.commandWork != nil && tab.browser.commandWork != work)
            work = tab.browser.commandWork
            #expect(controller.showTab(first))
            #expect(tab.browser.commandWindow == nil && tab.browser.transferWindow === controller.window)
        }
        try await until { backend.isHolding }
        if closing { autoreleasepool { #expect(asking.map { controller.closeTab($0) } == true) } }
        backend.release()
        await work?.value
        work = nil
        if closing {
            #expect(asking == nil)
            #expect(windows.alerts.isEmpty)
        } else {
            let alert = try #require(windows.alerts.first)
            #expect(windows.alerts.count == 1 && alert.window === controller.window)
            #expect(asking.map { controller.isOnShow($0) } == false)
            #expect(backend.uploaded.isEmpty)
            alert.answer(.alertThirdButtonReturn)
            windows.alerts.removeAll()
        }
        #expect(backend.uploaded.isEmpty && environment.services.transfers.jobs.isEmpty)
        #expect(tree.snapshot().filter { !$0.hasPrefix("environment/") } == Self.files)
    }

    /// An archive's opening, as a pane on show or in the background asks for it.
    @MainActor private final class OpeningPane: ArchiveOpeningPane {
        let tab: Pane
        var stopped = false
        var extracted: [URL] = []
        var shownCopies: [URL] = []
        init(_ tab: Pane) { self.tab = tab }
        var archiveOpenRevision: Int { tab.browser.archiveOpenRevision }
        var commandWindow: NSWindow? { tab.browser.commandWindow }
        var isOnShow: () -> Bool { tab.browser.isOnShow }
        var archiveQueue: TransferQueue { tab.browser.archiveQueue }
        var presentAlert: BrowserWindows.Alert { tab.browser.presentAlert }
        func browseArchive(_ archive: URL) {}
        func showArchiveCopy(_ folder: URL) { shownCopies.append(folder) }
        func showOpening(_ archive: URL?, stop: (() -> Void)?) { if archive == nil { stopped = true } }
        func extractArchive(_ archive: URL) { extracted.append(archive) }
    }

    /// Asks about a big archive through the fixture's window boundary, which records the question.
    private static func confirm(through windows: RecordingWindows) -> ArchiveOpening.Confirm {
        { [weak windows] archive, _, window, answer in
            let alert = NSAlert()
            alert.messageText = archive.lastPathComponent
            windows?.boundary.alert(alert, window, answer)
        }
    }

    /// A trash that waits for the test, then finds the disk has no Trash.
    private final class FailingTrash {
        private var waiting: CheckedContinuation<Void, Never>?
        var isWaiting: Bool { waiting != nil }
        func move(_ urls: [URL], _ undo: UndoManager?) async throws {
            let items = try urls.map { try ChosenFile($0).snapshot }
            await withCheckedContinuation { waiting = $0 }
            throw FileOps.NoTrash(items: items)
        }
        func fail() {
            let held = waiting
            waiting = nil
            held?.resume()
        }
    }

    private final class TrashContext: LocalFileCommandContext {
        var navigationRevision = 0
        var visibilityRevision = 0
        var selectionRevision = 0
        var targetDirectory: URL?
        var selectedURLs: [URL] = []
        var rowURLs: [URL] = []
        var commandWindow: NSWindow? { nil }
        var transferWindow: NSWindow? { nil }
        var shown = true
        var hideOnRefresh = false
        lazy var isOnShow: () -> Bool = { [unowned self] in shown }
        var presentAlert: BrowserWindows.Alert
        var undoManager: UndoManager? { nil }
        var commandWork: Task<Void, Never>?
        var refreshes = 0
        init(present: @escaping BrowserWindows.Alert) { presentAlert = present }
        func selectWhenShown(_ urls: [URL]) {}
        func renameWhenShown(_ url: URL, in directory: URL) {}
        func refresh() {
            refreshes += 1
            if hideOnRefresh { shown = false }
        }
        func presentFileError(_ error: Error) {}
    }

    @Test func aPanesOwnDecisionIsNotMadeForAHiddenTab() async throws {
        let fixture = try Fixture(Self.files + ["big.zip"])
        defer { fixture.close() }
        let controller = fixture.controller
        await fixture.loaded()
        let tab = controller.pane
        let before = fixture.tree.snapshot()

        // Open or Extract a big archive: asked only of a tab on show.
        let archive = fixture.url("big.zip"), folder = fixture.url("cache/big/contents")
        let opening = OpeningPane(tab)
        let inspection = PreviewReadGate<Void>()
        ArchiveOpening.open(archive, copy: (folder, false), from: opening, inspect: { _ in
            _ = try? await inspection.read()
            return Archiver.Inspection(entries: 1, bytes: 3 << 30, complete: true)
        }, confirm: Self.confirm(through: fixture.windows))
        await inspection.waitUntilStarted()
        let other = try #require(controller.openPaneTab(at: fixture.url("b")))
        await other.browser.directoryReads.task?.value
        inspection.finish(.success(()))
        try await until { opening.stopped || !fixture.windows.alerts.isEmpty }
        #expect(fixture.windows.alerts.isEmpty && opening.extracted.isEmpty && opening.shownCopies.isEmpty)
        #expect(shows(tab, fixture.url("a")))
        #expect(fixture.tree.snapshot() == before)

        // Delete Immediately, offered after a Trash that failed, only while the pane is on show: hidden before the
        // failure arrives, or while the deletion plan is read.
        var offered: [String] = []
        for hiding in ["before the failure", "away and back", "while the plan is read", "never"] {
            let context = TrashContext { alert, _, _ in offered.append(alert.messageText) }
            let commands = LocalFileCommands(context: context, files: fixture.services.files)
            let trash = FailingTrash()
            let work = try #require(commands.trash([fixture.url("a/one.txt")], moving: trash.move))
            try await until { trash.isWaiting }
            if hiding == "before the failure" { context.shown = false }
            if hiding == "away and back" { context.visibilityRevision += 1 }
            if hiding == "while the plan is read" { context.hideOnRefresh = true }
            trash.fail()
            await work.value
            #expect(offered.count == (hiding == "never" ? 1 : 0), "Hidden \(hiding)")
            #expect(context.refreshes > 0)
            offered.removeAll()
        }
        #expect(fixture.tree.snapshot() == before)

        // Delete Immediately itself: hidden while its plan is read, nothing is asked; on show, it is.
        #expect(controller.showTab(tab))
        tab.browser.select([fixture.url("a/one.txt")])
        tab.browser.deleteImmediately(nil)
        let asking = tab.browser.commandWork
        #expect(controller.showTab(other))
        #expect(controller.showTab(tab))
        await asking?.value
        #expect(fixture.windows.alerts.isEmpty)
        await tab.browser.directoryReads.task?.value
        tab.browser.select([fixture.url("a/one.txt")])
        tab.browser.deleteImmediately(nil)
        await tab.browser.commandWork?.value
        #expect(fixture.windows.alerts.count == 1)
        #expect(fixture.tree.snapshot() == before)
    }

    @Test(arguments: [false, true])
    func partiallyTrashedSelectionStillOffersItsRemainingItem(userChangedSelection: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        var offers: [String] = []
        let context = TrashContext { alert, _, _ in offers.append(alert.messageText) }
        let commands = LocalFileCommands(context: context, files: fixture.services.files)
        let moved = fixture.url("a/one.txt"), remaining = fixture.url("b/two.txt")
        context.selectedURLs = [moved, remaining]
        let work = try #require(commands.trash(context.selectedURLs) { _, _ in
            context.selectedURLs = [remaining]
            if userChangedSelection { context.selectionRevision += 1 }
            throw FileOps.NoTrash(items: [try ChosenFile(remaining).snapshot])
        })
        await work.value
        #expect(offers.count == (userChangedSelection ? 0 : 1))
        if !userChangedSelection { #expect(offers.first?.contains(remaining.lastPathComponent) == true) }
        #expect(fixture.tree.snapshot() == Self.files)
    }

    @Test(arguments: [true, false])
    func deletionApprovalExpiresAfterLeavingTheTabOrSelection(changeTab: Bool) async throws {
        let fixture = try Fixture(Self.files + ["a/one.txt.bak", "b/one.txt"])
        defer { fixture.close() }
        let controller = fixture.controller, tab = controller.pane
        let other = try #require(controller.openPaneTab(at: fixture.url("b")))
        await fixture.loaded()
        try #require(controller.showTab(tab))
        let file = fixture.url("a/one.txt"), neighbour = fixture.url("a/one.txt.bak")
        let before = fixture.tree.snapshot()
        tab.browser.select([file])
        try #require(tab.browser.selectedURLs == [file])
        let ownsDecision = tab.browser.currentSelectionDecision().isCurrent
        var checks = 0, finished = false
        await Deletion.confirm(.selection([file]), in: controller.window, files: fixture.services.files, canAsk: {
            checks += 1
            return ownsDecision()
        }, present: fixture.windows.boundary.alert) { finished = true }.value
        let stale = try #require(fixture.windows.alerts.first)
        fixture.windows.alerts.removeAll()
        if changeTab {
            try #require(controller.showTab(other))
            try #require(controller.showTab(tab))
        } else {
            tab.browser.select([neighbour])
            tab.browser.select([file])
        }
        try #require(tab.browser.selectedURLs == [file])
        stale.answer(.alertFirstButtonReturn)
        #expect(checks == 2 && !ownsDecision() && !finished)
        #expect(fixture.tree.snapshot() == before)

        await Deletion.confirm(.selection([file]), in: controller.window, files: fixture.services.files,
                               canAsk: tab.browser.currentSelectionDecision().isCurrent, present: fixture.windows.boundary.alert) {
            finished = true
        }.value
        let fresh = try #require(fixture.windows.alerts.first)
        fixture.windows.alerts.removeAll()
        fresh.answer(.alertFirstButtonReturn)
        try await until { finished }
        #expect(fixture.tree.snapshot() == before.filter { $0 != "a/one.txt" })
    }

    /// A big archive whose opening tab went to the background is asked about for a pane on show that waits for it too;
    /// with no waiting pane on show, nobody is asked and nothing is unpacked.
    @Test(arguments: [true, false])
    func aBigArchiveIsAskedAboutForAWaitingPaneOnShow(waiterOnShow: Bool) async throws {
        let fixture = try Fixture(Self.files + ["big.zip"], secondPane: "c")
        defer { fixture.close() }
        let controller = fixture.controller
        await fixture.loaded()
        let before = fixture.tree.snapshot()
        let archive = fixture.url("big.zip"), folder = fixture.url("cache/big/contents")
        let inspection = PreviewReadGate<Void>()
        let inspect: @Sendable (URL) async -> Archiver.Inspection = { _ in
            _ = try? await inspection.read()
            return Archiver.Inspection(entries: 1, bytes: 3 << 30, complete: true)
        }
        let opener = OpeningPane(controller.sides[0].pane), waiting = OpeningPane(controller.sides[1].pane)
        ArchiveOpening.open(archive, copy: (folder, false), from: opener, inspect: inspect, confirm: Self.confirm(through: fixture.windows))
        await inspection.waitUntilStarted()
        ArchiveOpening.open(archive, copy: (folder, false), from: waiting, inspect: inspect, confirm: Self.confirm(through: fixture.windows))
        try #require(controller.openPaneTab(at: fixture.url("b"), inSide: 0) != nil)
        if !waiterOnShow { try #require(controller.openPaneTab(at: fixture.url("b"), inSide: 1) != nil) }
        await fixture.loaded()
        #expect(!controller.isOnShow(opener.tab) && controller.isOnShow(waiting.tab) == waiterOnShow)

        inspection.finish(.success(()))
        try await until { opener.stopped || !fixture.windows.alerts.isEmpty }
        if waiterOnShow {
            let alert = try #require(fixture.windows.alerts.first)
            #expect(fixture.windows.alerts.count == 1 && alert.window === controller.window)
            alert.answer(.alertThirdButtonReturn)
            fixture.windows.alerts.removeAll()
            try await until { opener.stopped && waiting.stopped }
        } else {
            #expect(fixture.windows.alerts.isEmpty)
        }
        #expect(waiting.stopped)
        #expect(opener.extracted.isEmpty && waiting.extracted.isEmpty)
        #expect(opener.shownCopies.isEmpty && waiting.shownCopies.isEmpty)
        #expect(fixture.tree.snapshot() == before)
    }

    @Test func onlyATabOnShowDecidesWhereTheNextWindowOpens() async throws {
        let reads = ControlledDirectoryReads()
        let fixture = try Fixture(at: "b", reads: Self.heldReads(reads))
        defer { reads.stop(); fixture.close() }
        let controller = fixture.controller
        let preferences = fixture.services.preferences
        let shown = controller.pane
        let shownRead = try await reads.request(for: fixture.url("b"))
        let hidden = try #require(controller.openPaneTab(at: fixture.url("c")))
        let hiddenRead = try await reads.request(for: fixture.url("c"))
        #expect(controller.showTab(shown))
        let shownTask = shown.browser.directoryReads.task, hiddenTask = hidden.browser.directoryReads.task

        shownRead.finish(.success([try await entry(fixture.url("b/two.txt"))]))
        await shownTask?.value
        #expect(preferences.lastLocation.map(PathSpelling.short) == PathSpelling.short(fixture.url("b")))
        hiddenRead.finish(.success([]))
        await hiddenTask?.value
        #expect(shows(hidden, fixture.url("c")) && !controller.isOnShow(hidden))
        #expect(preferences.lastLocation.map(PathSpelling.short) == PathSpelling.short(fixture.url("b")))
        #expect(fixture.tree.snapshot() == Self.files)
    }

    /// A closed window is no window to ask in: a question for a tab in the background takes its fallback then.
    @Test func aBackgroundTabOfAClosedWindowHasNoWindowToAskIn() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let controller = fixture.controller
        controller.window?.isReleasedWhenClosed = false
        await fixture.loaded()
        let hidden = controller.pane
        try #require(controller.openPaneTab(at: fixture.url("b")) != nil)
        await fixture.loaded()
        #expect(hidden.browser.commandWindow == nil && hidden.browser.transferWindow === controller.window)
        controller.close()
        #expect(hidden.browser.transferWindow == nil)
    }

    @Test(arguments: [false, true])
    func anOpeningServerFolderGoesOnInTheBackground(closing: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let controller = fixture.controller
        await fixture.loaded()
        weak var opener: Pane?
        let gate = PreviewReadGate<URL>()
        var work: Task<Void, Never>?
        let shown: Pane = try autoreleasepool {
            let tab = try #require(controller.openPaneTab(at: fixture.url("b")))
            opener = tab
            work = controller.openFolder(in: tab, notice: .init(symbol: "server.rack", text: "Opening"),
                                         operation: { try await gate.read() }, failed: { _ in })
            #expect(tab.notices.bar?.view.window === controller.window)
            let first = controller.sides[0].tabs[0]
            #expect(controller.showTab(first))
            return first
        }
        await gate.waitUntilStarted()
        if closing { autoreleasepool { #expect(opener.map { controller.closeTab($0) } == true) } }
        #expect(controller.pane.notices.bar == nil)
        controller.updatePaneBars()
        #expect(controller.pane.notices.bar == nil)
        #expect(controller.split.splitViewItems[1].topAlignedAccessoryViewControllers.isEmpty)
        gate.finish(.success(fixture.url("c")))
        await work?.value
        work = nil
        if closing {
            #expect(opener == nil)
        } else {
            let tab = try #require(opener)
            #expect(shows(tab, fixture.url("c")) && !controller.isOnShow(tab))
            await tab.browser.directoryReads.task?.value
        }
        #expect(controller.pane === shown && shows(shown, fixture.url("a")))
        #expect(controller.window?.title == "a" && controller.pane.notices.bar == nil)
        #expect(fixture.tree.snapshot() == Self.files)
    }

    /// Keep a bad request out of AppKit, which warns that the responder could outlive its view.
    private final class FocusWindow: NSWindow {
        private(set) var detachedRequests = 0

        override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
            if let view = responder as? NSView, view.window !== self {
                detachedRequests += 1
                return false
            }
            return super.makeFirstResponder(responder)
        }
    }

    @Test func onlyAnAttachedBrowserAndItsCurrentViewCanTakeFocus() throws {
        let environment = try IndependentEnvironment()
        let browser = BrowserViewController(services: environment.services)
        let frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        let owner = FocusWindow(contentRect: frame, styleMask: .titled, backing: .buffered, defer: false)
        let other = FocusWindow(contentRect: frame, styleMask: .titled, backing: .buffered, defer: false)
        owner.isReleasedWhenClosed = false
        other.isReleasedWhenClosed = false
        defer {
            browser.stopBackgroundWork()
            owner.contentViewController = nil
            owner.close()
            other.close()
            withExtendedLifetime(environment) {}
        }
        #expect(!browser.focus(in: owner) && !browser.isViewLoaded)
        owner.contentViewController = browser
        #expect(browser.focus(in: owner) && owner.firstResponder === browser.focusView)
        #expect(!browser.focus(in: other))
        try #require(owner.makeFirstResponder(nil))
        browser.isOnShow = { false }
        #expect(!browser.focus(in: owner) && owner.firstResponder !== browser.focusView)
        browser.isOnShow = { true }
        browser.outlineScrollView.documentView = nil
        try #require(browser.view.window === owner && browser.focusView.window == nil)
        #expect(!browser.focus(in: owner))
        browser.outlineScrollView.documentView = browser.outlineView
        #expect(browser.focus(in: owner))
        try #require(owner.makeFirstResponder(nil))
        owner.contentViewController = nil
        #expect(!browser.focus(in: owner))
        #expect(owner.detachedRequests == 0 && other.detachedRequests == 0)
    }

    @Test func nothingPresentsForATabThatIsNotOnShow() async throws {
        let tree = try TestTree(Self.files)
        let windows = RecordingWindows()
        let shownGate = PreviewReadGate<Void>(), hiddenGate = PreviewReadGate<Void>()
        let provider = PreviewTestProvider(root: tree.url("provider"), files: ["shown.txt": Data("shown".utf8),
                                                                              "hidden.txt": Data("hidden".utf8)],
                                           gates: ["shown.txt": shownGate, "hidden.txt": hiddenGate])
        try FileManager.default.createDirectory(at: tree.url("provider"), withIntermediateDirectories: true)
        for name in ["shown.txt", "hidden.txt"] { try Data().write(to: tree.url("provider/\(name)")) }
        let environment = try PreviewEnvironment(tree, windows: windows.boundary, providers: [provider])
        _ = NSApplication.shared
        let controller = BrowserWindowController(location: tree.url("provider"), services: environment.services)
        controller.split.splitView.autosaveName = nil
        controller.window?.setFrameAutosaveName("")
        defer {
            controller.allPanes.forEach { $0.stopBackgroundWork() }
            controller.close()
        }
        let tab = controller.pane
        await tab.browser.directoryReads.task?.value
        let other = try #require(controller.openPaneTab(at: tree.url("b")))
        await other.browser.directoryReads.task?.value
        #expect(controller.showTab(tab))
        // Without a window the panel's own window checks don't apply: whether the tab is on show is what decides.
        controller.window?.contentViewController = nil

        tab.browser.select([tree.url("provider/shown.txt")])
        tab.browser.previewWithMacOS(nil)
        let presented = try #require(tab.browser.fetches.action)
        await shownGate.waitUntilStarted()
        shownGate.finish(.success(()))
        await presented.value
        #expect(windows.systemPreviews == 1)

        tab.browser.select([tree.url("provider/hidden.txt")])
        tab.browser.previewWithMacOS(nil)
        let deferred = try #require(tab.browser.fetches.action)
        await hiddenGate.waitUntilStarted()
        #expect(controller.showTab(other))
        #expect(other.browser.viewIfLoaded?.window == nil && controller.window?.firstResponder !== other.browser.focusView)
        hiddenGate.finish(.success(()))
        await deferred.value
        #expect(windows.systemPreviews == 1 && windows.alerts.isEmpty)
        #expect(tree.snapshot().filter { !$0.hasPrefix("environment/") }
            == (Self.files + ["provider/", "provider/hidden.txt", "provider/shown.txt"]).sorted())
    }

    @Test(arguments: [false, true])
    func openingAFetchedFileBelongsToTheOriginalTabPresentation(openWith: Bool) async throws {
        let tree = try TestTree("provider/", "provider/held.txt", "other/")
        let gate = PreviewReadGate<Void>(), windows = RecordingWindows()
        let provider = PreviewTestProvider(root: tree.url("provider"), files: ["held.txt": Data([1])], gates: ["held.txt": gate])
        let environment = try PreviewEnvironment(tree, windows: windows.boundary, providers: [provider])
        defer { windows.detach() }
        let controller = try windows.open(tree.url("provider"), services: environment.services)
        let tab = controller.pane
        let other = try #require(controller.openPaneTab(at: tree.url("other")))
        await tab.browser.directoryReads.task?.value
        await other.browser.directoryReads.task?.value
        try #require(controller.showTab(tab))
        let file = try await entry(tree.url("provider/held.txt"))
        var opened: [URL] = []
        func open() {
            if openWith {
                tab.browser.open([file.url], withApplicationAt: tree.url("Editor.app")) { urls, _, _ in opened += urls }
            } else {
                tab.browser.open([file], applicationForFile: { _ in nil }, batchOpener: { urls, _ in opened += urls },
                                 fileOpener: { opened.append($0) })
            }
        }
        open()
        let waiting = try #require(tab.browser.fetches.action)
        await gate.waitUntilStarted()
        try #require(controller.showTab(other))
        try #require(controller.showTab(tab))
        gate.finish(.success(()))
        await waiting.value
        #expect(opened.isEmpty && windows.alerts.isEmpty)
        open()
        await tab.browser.fetches.action?.value
        #expect(opened == [file.url])
    }

    // MARK: - Catching up

    @Test func aHiddenResultsTabCatchesUpOnceWhenShown() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let controller = fixture.controller
        await fixture.loaded()
        let results = controller.pane
        var waiting: [CheckedContinuation<Void, Never>] = []
        results.search = PaneSearch(pane: results, services: fixture.services, waitForRefresh: {
            await withCheckedContinuation { waiting.append($0) }
        })
        controller.go(.search("one", scope: fixture.url("a")))
        await results.search.task?.value
        let other = try #require(controller.openPaneTab(at: fixture.url("b")))
        await other.browser.directoryReads.task?.value
        let ran = results.search.latest

        controller.indexChanged()
        controller.indexChanged()
        #expect(results.search.latest == ran && results.missedIndexChanges != nil)
        #expect(controller.showTab(results))
        #expect(results.search.latest == ran + 1 && results.missedIndexChanges == nil)
        await results.search.task?.value
        controller.indexChanged()
        #expect(results.search.latest == ran + 1)

        // A refresh already waiting when the tab is hidden waits for it to come back.
        results.search.refresh()
        try await until { !waiting.isEmpty }
        #expect(controller.showTab(other))
        waiting.removeFirst().resume()
        try await until { results.missedIndexChanges != nil }
        #expect(results.search.latest == ran + 1)
        #expect(controller.showTab(results))
        #expect(results.search.latest == ran + 2)
        await results.search.task?.value
        for waiter in waiting { waiter.resume() }

        // Where a tab is to go first waits until it is shown, unless it is sent elsewhere before.
        let later = Destination.search("two", scope: fixture.url("b"))
        #expect(controller.showTab(other))
        results.deferred = later
        #expect(controller.showTab(results))
        #expect(results.destination == later && results.deferred == nil)
        await results.search.task?.value
        #expect(controller.showTab(other))
        results.deferred = later
        controller.go(.folder(fixture.url("c")), in: results)
        #expect(results.deferred == nil)
        #expect(controller.showTab(results))
        #expect(shows(results, fixture.url("c")))
        await results.browser.directoryReads.task?.value
        #expect(fixture.tree.snapshot() == Self.files)
    }
}

extension ColorThemeTests {
    @Test func aThemeChangeWhileHiddenIsAppliedWhenShown() async throws {
        let saved = ThemeStyle.options, contrast = ThemeStyle.highContrast
        defer { ThemeStyle.apply(saved, windows: [], highContrast: contrast) }
        let tree = try TestTree("a/", "a/one.txt", "b/", "b/two.txt")
        _ = NSApplication.shared
        let controller = BrowserWindowController(location: tree.url("a"), services: testEnvironment.services)
        controller.split.splitView.autosaveName = nil
        controller.window?.setFrameAutosaveName("")
        defer {
            controller.allPanes.forEach { $0.stopBackgroundWork() }
            controller.window?.contentViewController = nil
            controller.close()
        }
        let window = try #require(controller.window)
        let appearance = try #require(NSAppearance(named: .darkAqua))
        window.appearance = appearance
        ThemeStyle.apply(ColorThemeOptions(palette: .purple), windows: [window], highContrast: false)
        let hidden = controller.pane
        await hidden.browser.directoryReads.task?.value
        let shown = try #require(controller.openPaneTab(at: tree.url("b")))
        await shown.browser.directoryReads.task?.value
        ThemeStyle.apply(ColorThemeOptions(palette: .green), windows: [window], highContrast: false)
        try #require(ThemeStyle.colorsSurfaces)

        func resolved(_ color: NSColor) -> NSColor? {
            var rgb: NSColor?
            appearance.performAsCurrentDrawingAppearance { rgb = color.usingColorSpace(.sRGB) }
            return rgb
        }
        let expected = resolved(ThemeStyle.surface(.content))
        #expect(resolved(shown.browser.outlineView.backgroundColor) == expected)
        #expect(resolved(hidden.browser.outlineView.backgroundColor) != expected)
        #expect(controller.showTab(hidden))
        #expect(resolved(hidden.browser.outlineView.backgroundColor) == expected)
        #expect(resolved(hidden.browser.outlineScrollView.backgroundColor) == expected)
        let backdrop = try #require(hidden.host.view.subviews.compactMap { $0 as? ThemeSurfaceView }.first)
        #expect(try chromePixel(backdrop, at: NSPoint(x: 4, y: 4), appearance: appearance)
            == chromeColorPixel(ThemeStyle.surface(.content), appearance: appearance))
        #expect(tree.snapshot() == ["a/", "a/one.txt", "b/", "b/two.txt"])
    }
}

/// With the other pruning test in one serialized suite, so neither prunes the other's copies.
extension CacheRemovalTests {
    @Test func aCopyShownOnlyByABackgroundTabIsKept() async throws {
        let tree = try TestTree("a/", "a/one.txt", "Shown.zip", "Other.zip", "outside/", "outside/keep.txt")
        let environment = try IndependentEnvironment()
        let shownCopy = try ArchiveCacheCopies.copy(of: tree.url("Shown.zip"), linkingTo: tree.url("outside"), usedDaysAgo: 2)
        let other = try ArchiveCacheCopies.copy(of: tree.url("Other.zip"), linkingTo: tree.url("outside"), usedDaysAgo: 2)
        _ = NSApplication.shared
        let controller = BrowserWindowController(location: tree.url("a"), services: environment.services)
        controller.split.splitView.autosaveName = nil
        controller.window?.setFrameAutosaveName("")
        defer {
            [shownCopy, other].forEach(ArchiveCache.remove)
            controller.allPanes.forEach { $0.stopBackgroundWork() }
            controller.window?.contentViewController = nil
            controller.close()
        }
        let first = controller.pane
        await first.browser.directoryReads.task?.value
        let top = shownCopy.appending(path: "contents", directoryHint: .isDirectory)
        let hidden = try #require(controller.openPaneTab(at: top))
        await hidden.browser.directoryReads.task?.value
        #expect(controller.showTab(first))
        let kept = BrowserWindowController.archiveCopiesShown(in: [controller])
        #expect(kept == [top.lexicallyStandardized.path])
        ArchiveCache.prune(keeping: kept)
        #expect(FileManager.default.fileExists(atPath: shownCopy.path))
        #expect(!FileManager.default.fileExists(atPath: other.path))
        #expect(tree.snapshot() == ["Other.zip", "Shown.zip", "a/", "a/one.txt", "outside/", "outside/keep.txt"])
    }
}
