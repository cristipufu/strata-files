import AppKit
import CryptoKit
import Testing
@testable import Strata
@testable import StrataAI
@testable import StrataConnections
@testable import StrataDev
@testable import StrataFiles
@testable import StrataQueue
@testable import StrataModel
@testable import StrataSearch

struct TransferContextTests {
    private final class Environment {
        let testEnvironment: IndependentEnvironment
        let preferences: Prefs
        var defaults: UserDefaults { preferences.defaults }
        let storage: SecureStorage.Context
        let history: OperationLog
        let queue: TransferQueue
        lazy var services = BrowserServices.configured(
            transfers: queue, visits: Frecency(preferences: defaults), windows: .headless,
            remote: testEnvironment.services.remote, containers: testEnvironment.services.containers,
            containerStore: testEnvironment.services.containerStore, clipboard: testEnvironment.services.clipboard)

        init(_ tree: TestTree) throws {
            preferences = try Prefs.isolated()
            testEnvironment = try IndependentEnvironment(preferences: preferences)
            storage = SecureStorage.Context(directory: tree.url("state"), caches: tree.url("state/Caches"),
                                             key: SymmetricKey(data: Data(repeating: 9, count: 32)))
            history = OperationLog(storage: storage, copies: testEnvironment.services.copies)
            queue = TransferQueue(preferences: preferences, history: history, copies: testEnvironment.services.copies)
        }
    }

    @Test func queueUsesItsOwnCurrentPreferencesAndExplicitOverrides() async throws {
        let tree = try TestTree("a.txt", "ab.txt", "out/", "state/")
        let env = try Environment(tree)
        for verify in [false, true] {
            env.preferences.verifyCopies = verify
            let copy = env.queue.enqueue([tree.url("a.txt")], to: tree.url("out"), mode: .copy,
                                         undo: nil, conflicts: .keepBoth)
            #expect(copy.options.verify == verify)
            await copy.finished()
            #expect(copy.failures.isEmpty && copy.state == .finished)
            let move = env.queue.enqueue(moves: [], mode: .move, undo: nil, conflicts: .keepBoth)
            #expect(move.options.verify == verify)
            await move.finished()
            let explicit = env.queue.enqueue([], to: tree.url("out"), mode: .copy, verify: !verify,
                                             undo: nil, conflicts: .keepBoth)
            #expect(explicit.options.verify == !verify)
            await explicit.finished()
        }
        #expect(env.history.entries.count == 2)
        #expect(tree.text("a.txt") == "a.txt" && tree.text("ab.txt") == "ab.txt")
        #expect(tree.snapshot() == ["a.txt", "ab.txt", "out/", "out/a 2.txt", "out/a.txt", "state/", "state/Caches/", "state/history.sealed"])
    }

    @Test func transferHistoryAndRepeatedUndoStayWithTheirOwner() async throws {
        let tree = try TestTree("a.txt", "ab.txt", "other/", "other/a.txt", "out/", "link -> a.txt", "state/")
        let env = try Environment(tree)
        let undo = UndoManager()
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        let job = env.queue.enqueue([tree.url("a.txt")], to: tree.url("out"), mode: .move,
                                    undo: undo, conflicts: .keepBoth)
        await job.finished()
        undo.endUndoGrouping()
        #expect(job.failures.isEmpty && job.state == .finished)
        let id = try #require(env.history.entries.first?.id)
        let moved = ["ab.txt", "link -> a.txt", "other/", "other/a.txt", "out/", "out/a.txt", "state/", "state/Caches/", "state/history.sealed"]
        let restored = ["a.txt", "ab.txt", "link -> a.txt", "other/", "other/a.txt", "out/", "state/", "state/Caches/", "state/history.sealed"]
        #expect(tree.snapshot() == moved)
        for _ in 0..<3 {
            undo.undo()
            await FileOps.undoWork?.value
            #expect(OperationLog(storage: env.storage, copies: .live).entries.first?.undone == true)
            #expect(tree.snapshot() == restored)
            undo.redo()
            await FileOps.undoWork?.value
            #expect(OperationLog(storage: env.storage, copies: .live).entries.first?.undone == false)
            #expect(tree.snapshot() == moved)
        }
        #expect(!OperationLog.shared.entries.contains { $0.id == id })
        // Identity, not the saved path, determines whether Undo may touch an item.
        try FileManager.default.moveItem(at: tree.url("out/a.txt"), to: tree.url("out/original.txt"))
        try tree.add(["out/a.txt"])
        undo.undo()
        await FileOps.undoWork?.value
        #expect(tree.text("out/a.txt") == "out/a.txt")
        #expect(tree.text("out/original.txt") == "a.txt")
        #expect(tree.snapshot() == ["ab.txt", "link -> a.txt", "other/", "other/a.txt", "out/", "out/a.txt",
                                   "out/original.txt", "state/", "state/Caches/", "state/history.sealed"])
    }

    @Test(.archiveWorkerApp) func undoingAnExtractTrashesOnlyWhatItMade() async throws {
        // A name of its own, so the Trash never has to rename it: the cleanup below finds it by that name.
        let payload = "payload \(UUID().uuidString)"
        let tree = try TestTree("\(payload)/", "\(payload)/one.txt", "out/", "out/\(payload)/", "out/\(payload)/one.txt",
                                "out/\(payload).bak", "state/")
        let env = try Environment(tree)
        let compress = ArchiveJob(.compress([tree.url("\(payload)/one.txt")]), undo: nil)
        env.queue.add(compress)
        await compress.finished()
        let archive = try #require(compress.result)
        let undo = UndoManager()
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        let extract = ArchiveJob(.extract(archive, into: tree.url("out")), undo: undo)
        env.queue.add(extract)
        await extract.finished()
        undo.endUndoGrouping()
        #expect(extract.state == .finished, "\(extract.errorMessage ?? "No extraction error reported")")
        // The zip holds the folder with the file; that name is taken, so it lands numbered.
        let before = ["out/", "out/\(payload).bak", "out/\(payload)/", "out/\(payload)/one.txt", "\(payload)/",
                      "\(payload)/one.txt", "\(payload)/one.txt.zip", "state/", "state/Caches/", "state/history.sealed"].sorted()
        let extracted = (before + ["out/\(payload) 2/", "out/\(payload) 2/one.txt"]).sorted()
        #expect(tree.snapshot() == extracted)
        // Each Undo's Redo brings the folder back out of the Trash. If a step fails in between, it comes out here: this
        // History isn't the one `removeFromTrash` reads, so it's found where the Trash puts it, as the folder it was.
        let identity = try #require(OperationLog.identity(tree.url("out/\(payload) 2").path))
        let trash = try FileManager.default.url(for: .trashDirectory, in: .userDomainMask, appropriateFor: tree.url("out"),
                                                create: false)
        defer { TestTree.removeFromTrash(trash.appending(path: "\(payload) 2"), matching: identity) }
        for _ in 0..<2 {
            undo.undo()
            await FileOps.undoWork?.value
            #expect(tree.snapshot() == before)
            undo.redo()
            await FileOps.undoWork?.value
            #expect(tree.snapshot() == extracted && tree.text("out/\(payload) 2/one.txt") == "\(payload)/one.txt")
        }
        // What took the extracted folder's place is never what Undo trashes.
        try FileManager.default.moveItem(at: tree.url("out/\(payload) 2"), to: tree.url("out/extracted"))
        try tree.add(["out/\(payload) 2"])
        undo.undo()
        await FileOps.undoWork?.value
        #expect(tree.text("out/\(payload) 2") == "out/\(payload) 2")
        #expect(tree.text("out/\(payload)/one.txt") == "out/\(payload)/one.txt")
        #expect(tree.snapshot() == (before + ["out/extracted/", "out/extracted/one.txt", "out/\(payload) 2"]).sorted())
    }

    @Test(.archiveWorkerApp) func queuedArchivesRecordInTheirOwnersHistory() async throws {
        let tree = try TestTree("source/a.txt", "ab.txt", "out/", "state/")
        let env = try Environment(tree)
        let compress = ArchiveJob(.compress([tree.url("source")]), undo: nil)
        env.queue.add(compress)
        await compress.finished()
        #expect(compress.state == .finished)
        let archive = try #require(compress.result)
        let extract = ArchiveJob(.extract(archive, into: tree.url("out")), undo: nil)
        env.queue.add(extract)
        await extract.finished()
        #expect(extract.state == .finished, "\(extract.errorMessage ?? "No extraction error reported")")
        #expect(env.history.entries.count == 2)
        let ids = Set(env.history.entries.map(\.id))
        #expect(Set(OperationLog(storage: env.storage, copies: .live).entries.map(\.id)) == ids)
        #expect(!OperationLog.shared.entries.contains { ids.contains($0.id) })
        #expect(tree.text("out/source/a.txt") == "source/a.txt")
        #expect(tree.snapshot() == ["ab.txt", "out/", "out/source/", "out/source/a.txt", "source.zip", "source/", "source/a.txt", "state/", "state/Caches/", "state/history.sealed"].sorted())
    }

    @Test func crossDiskUndoAndRedoUseTheOriginalQueue() async throws {
        let volume = try await ScratchVolume.make()
        do {
            let tree = try TestTree("a.txt", "ab.txt", "state/")
            let env = try Environment(tree)
            env.preferences.verifyCopies = false
            let undo = UndoManager()
            undo.groupsByEvent = false
            undo.beginUndoGrouping()
            let job = env.queue.enqueue([tree.url("a.txt")], to: volume.root, mode: .move,
                                        undo: undo, conflicts: .keepBoth)
            await job.finished()
            undo.endUndoGrouping()
            #expect(job.failures.isEmpty && job.state == .finished)
            let id = try #require(env.history.entries.first?.id)
            for cycle in 0..<3 {
                undo.undo()
                await finishRelatedJobs(env.queue, tree: tree, volume: volume)
                #expect(env.queue.jobs.count == 2 + 2 * cycle)
                #expect(tree.snapshot() == ["a.txt", "ab.txt", "state/", "state/Caches/", "state/history.sealed"])
                #expect(!FileManager.default.fileExists(atPath: volume.url("a.txt").path))
                #expect(env.history.entries.first?.undone == true)
                undo.redo()
                await finishRelatedJobs(env.queue, tree: tree, volume: volume)
                #expect(env.queue.jobs.count == 3 + 2 * cycle)
                #expect(env.history.entries.first?.undone == false)
                #expect(try String(contentsOf: volume.url("a.txt"), encoding: .utf8) == "a.txt")
                #expect(tree.snapshot() == ["ab.txt", "state/", "state/Caches/", "state/history.sealed"])
            }
            #expect(env.history.entries.count == 1)
            #expect(!OperationLog.shared.entries.contains { $0.id == id })
            #expect(env.queue.jobs.compactMap { $0 as? TransferJob }.allSatisfy { !$0.options.verify })
            #expect(tree.snapshot() == ["ab.txt", "state/", "state/Caches/", "state/history.sealed"])
        } catch {
            await volume.eject()
            throw error
        }
        await volume.eject()
    }

    @Test func failedJobsRetryWithTheirHistoryAndCompletedJobsReleaseTheirQueue() async throws {
        let tree = try TestTree("out/", "state/")
        let env = try Environment(tree)
        var queue: TransferQueue? = TransferQueue(preferences: env.preferences, history: env.history, copies: .live)
        weak var owner: TransferQueue?
        owner = queue
        let job = try #require(queue).enqueue([tree.url("a.txt")], to: tree.url("out"), mode: .copy,
                                              undo: nil, conflicts: .keepBoth)
        await job.finished()
        #expect(job.canRetry && job.state == .failed)
        #expect(env.history.entries.isEmpty)
        try tree.add(["a.txt"])
        job.retryFailed()
        queue = nil
        await job.finished()
        #expect(job.state == .finished && job.failures.isEmpty)
        #expect(env.history.entries.count == 1)
        let id = try #require(env.history.entries.first?.id)
        #expect(!OperationLog.shared.entries.contains { $0.id == id })
        // The ticker may still be asleep. Wait for ownership to settle, not for an assumed timer interval.
        let deadline = ContinuousClock.now + .seconds(10)
        while owner != nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(owner == nil)
        #expect(job.state == .finished && !job.canRetry)
        #expect(tree.text("out/a.txt") == "a.txt")
        #expect(tree.snapshot() == ["a.txt", "out/", "out/a.txt", "state/", "state/Caches/", "state/history.sealed"])
    }

    @Test func bothPanesInEveryViewSendOnlyTheirSelectionToTheirOwnQueue() async throws {
        for mode in BrowserViewMode.ordered {
            let tree = try TestTree("left/a.txt", "left/ab.txt", "right/b.txt", "right/bb.txt", "state/")
            let env = try Environment(tree)
            let services = env.services
            let controller = makeWindow(tree.url("left"), second: tree.url("right"), services: services)
            defer { controller.window?.contentViewController = nil }
            let left = controller.browser
            let right = try #require(controller.otherBrowser)
            try await waitForBrowser(left)
            try await waitForBrowser(right)
            for (browser, selected) in [(left, tree.url("left/a.txt")), (right, tree.url("right/b.txt"))] {
                browser.setMode(mode, remember: false)
                controller.window?.makeFirstResponder(browser.focusView)
                try #require(controller.browser === browser)
                browser.select([selected])
                try #require(browser.selectedURLs.map(\.fileViewKey) == [selected.fileViewKey])
                controller.copyToOtherPane(nil)
                await finishRelatedJobs(env.queue, tree: tree)
            }
            #expect(env.queue.jobs.count == 2)
            #expect(env.history.entries.count == 2)
            #expect(env.queue.jobs.allSatisfy { $0.state == .finished && $0.failureCount == 0 })
            #expect(tree.text("right/a.txt") == "left/a.txt")
            #expect(tree.text("left/b.txt") == "right/b.txt")
            #expect(controller.window?.isVisible == false)
            #expect(tree.snapshot() == ["left/", "left/a.txt", "left/ab.txt", "left/b.txt", "right/", "right/a.txt",
                                       "right/b.txt", "right/bb.txt", "state/", "state/Caches/", "state/history.sealed"])
        }
    }

    @Test func replacementPanesAndBrowserCommandsKeepTheWindowServices() async throws {
        let tree = try TestTree("left/a.txt", "left/ab.txt", "right/", "third/", "state/")
        let env = try Environment(tree)
        let services = env.services
        let controller = makeWindow(tree.url("left"), second: tree.url("right"), services: services)
        defer { controller.window?.contentViewController = nil }
        controller.toggleDualPane(at: nil)
        controller.toggleDualPane(at: tree.url("third"))
        let other = try #require(controller.otherBrowser)
        #expect(other.services === services && controller.split.sidebar.services === services)
        try await waitForBrowser(other)
        other.transfer([tree.url("left/a.txt")], into: tree.url("third"), move: false)
        await finishRelatedJobs(env.queue, tree: tree)
        #expect(env.queue.jobs.count == 1)
        #expect(env.history.entries.count == 1)
        #expect(tree.text("third/a.txt") == "left/a.txt")
        #expect(tree.snapshot() == ["left/", "left/a.txt", "left/ab.txt", "right/", "state/", "state/Caches/", "state/history.sealed", "third/", "third/a.txt"])
    }

    @Test func windowNavigationAndSuggestionsUseTheirOwnVisitHistory() async throws {
        let first = try TestTree("start/", "visited/", "state/")
        let second = try TestTree("start/", "visited/", "state/")
        let a = try Environment(first), b = try Environment(second)
        let servicesA = a.services
        let servicesB = b.services
        let windowA = makeWindow(first.url("start"), services: servicesA)
        let windowB = makeWindow(second.url("start"), services: servicesB)
        defer {
            windowA.window?.contentViewController = nil
            windowB.window?.contentViewController = nil
        }
        windowA.navigate(to: first.url("visited"))
        windowB.navigate(to: second.url("visited"))
        try await waitForBrowser(windowA.browser)
        try await waitForBrowser(windowB.browser)
        #expect(servicesA.visits.ranked().map { $0.standardizedFileURL.fileViewKey }.contains(first.url("visited").standardizedFileURL.fileViewKey))
        #expect(!servicesA.visits.ranked().map { $0.standardizedFileURL.fileViewKey }.contains(second.url("visited").standardizedFileURL.fileViewKey))
        #expect(servicesB.visits.ranked().map { $0.standardizedFileURL.fileViewKey }.contains(second.url("visited").standardizedFileURL.fileViewKey))
        let suggestions = PathSuggestions(preferences: servicesA.preferences, places: servicesA.places, index: servicesA.index)
        suggestions.begin(at: first.url("start"))
        // One character excludes the index lookup.
        let matches = await suggestions.suggestions(for: "v", in: first.url("start"))
        #expect(matches.contains { $0.url.standardizedFileURL.fileViewKey == first.url("visited").standardizedFileURL.fileViewKey })
        #expect(!matches.contains { $0.url.standardizedFileURL.fileViewKey == second.url("visited").standardizedFileURL.fileViewKey })
        #expect(first.snapshot() == ["start/", "state/", "state/Caches/", "visited/"])
        #expect(second.snapshot() == ["start/", "state/", "state/Caches/", "visited/"])
    }

    @Test func bothSidebarDropModesUseTheWindowQueue() async throws {
        let tree = try TestTree("a.txt", "ab.txt", "places/", "folders/", "state/")
        let env = try Environment(tree)
        let services = env.services
        let sidebar = SidebarViewController(services: services)
        _ = sidebar.view
        let folderTree = try #require(sidebar.children.compactMap { $0 as? FolderTreeController }.first)
        let drag = FileDrag(tree.url("a.txt"))
        let outline = NSOutlineView()
        let place = SidebarItem(title: "places", target: .folder(tree.url("places")), symbol: "folder")
        #expect(sidebar.outlineView(outline, acceptDrop: drag, item: place, childIndex: NSOutlineViewDropOnItemIndex))
        let node = FolderNode(url: tree.url("folders"), title: "folders")
        #expect(folderTree.outlineView(outline, acceptDrop: drag, item: node, childIndex: NSOutlineViewDropOnItemIndex))
        await sidebar.fileDrops.settled()
        await folderTree.fileDrops.settled()
        await finishRelatedJobs(env.queue, tree: tree)
        #expect(env.queue.jobs.count == 2 && env.history.entries.count == 2)
        #expect(env.queue.jobs.allSatisfy { $0.state == .finished && $0.failureCount == 0 })
        #expect(tree.text("places/a.txt") == "a.txt" && tree.text("folders/a.txt") == "a.txt")
        #expect(tree.snapshot() == ["a.txt", "ab.txt", "folders/", "folders/a.txt", "places/", "places/a.txt", "state/", "state/Caches/", "state/history.sealed"])
    }

    @Test func commandDropThroughASidebarFolderLinkMovesAndUndoesOnTheDestinationDisk() async throws {
        let volume = try await ScratchVolume.make()
        let folder = volume.url("linked")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let tree = try TestTree("a.txt", "ab.txt", "target -> \(folder.path)", "state/")
        let env = try Environment(tree)
        let sidebar = SidebarViewController(services: env.services)
        _ = sidebar.view
        let outline = NSOutlineView()
        let place = SidebarItem(title: "target", target: .folder(tree.url("target")), symbol: "folder")
        let drag = FileDrag([tree.url("a.txt")], from: FileOutlineView(copies: env.services.copies), modifiers: .command)
        try #require(sidebar.outlineView(outline, acceptDrop: drag, item: place, childIndex: NSOutlineViewDropOnItemIndex))
        await sidebar.fileDrops.settled()
        await finishRelatedJobs(env.queue, tree: tree, volume: volume)
        let job = try #require(env.queue.jobs.first as? TransferJob)
        try #require(job.mode == .move && job.state == .finished && job.failures.isEmpty)
        #expect(TestTree.listing(of: folder) == ["a.txt"])
        #expect(try String(contentsOf: folder.appending(path: "a.txt"), encoding: .utf8) == "a.txt")
        #expect(tree.snapshot() == ["ab.txt", "state/", "state/Caches/", "state/history.sealed", "target -> \(folder.path)"])
        let entry = try #require(env.history.entries.first)
        try await env.history.undo(entry, undoManager: nil)
        await finishRelatedJobs(env.queue, tree: tree, volume: volume)
        #expect(tree.text("a.txt") == "a.txt" && tree.text("ab.txt") == "ab.txt")
        #expect(TestTree.listing(of: folder).isEmpty)
        #expect(tree.snapshot() == ["a.txt", "ab.txt", "state/", "state/Caches/", "state/history.sealed", "target -> \(folder.path)"])
        await volume.eject()
    }

    @Test func commandDropKeepsSelectedChildrenInsideTheirFolder() async throws {
        let volume = try await ScratchVolume.make()
        let folder = volume.url("target")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let tree = try TestTree("a/file", "a/link -> ../ab/file", "ab/file", "state/")
        let env = try Environment(tree)
        let sidebar = SidebarViewController(services: env.services)
        _ = sidebar.view
        let folders = try #require(sidebar.children.compactMap { $0 as? FolderTreeController }.first)
        let node = FolderNode(url: folder, title: "target")
        let drag = FileDrag([tree.url("a/file"), tree.url("a")], from: FileOutlineView(copies: env.services.copies), modifiers: .command)
        try #require(folders.outlineView(NSOutlineView(), acceptDrop: drag, item: node, childIndex: NSOutlineViewDropOnItemIndex))
        await folders.fileDrops.settled()
        await finishRelatedJobs(env.queue, tree: tree, volume: volume)
        let job = try #require(env.queue.jobs.first as? TransferJob)
        try #require(job.mode == .move && job.state == .finished && job.failures.isEmpty)
        #expect(job.sources.map(\.fileViewKey) == [tree.url("a").fileViewKey])
        #expect(TestTree.listing(of: folder) == ["a/", "a/file", "a/link -> ../ab/file"])
        #expect(tree.snapshot() == ["ab/", "ab/file", "state/", "state/Caches/", "state/history.sealed"])
        let entry = try #require(env.history.entries.first)
        try await env.history.undo(entry, undoManager: nil)
        await finishRelatedJobs(env.queue, tree: tree, volume: volume)
        #expect(tree.text("a/file") == "a/file" && tree.text("ab/file") == "ab/file")
        #expect(TestTree.listing(of: folder).isEmpty)
        #expect(tree.snapshot() == ["a/", "a/file", "a/link -> ../ab/file", "ab/", "ab/file", "state/", "state/Caches/", "state/history.sealed"])
        await volume.eject()
    }

    @Test(arguments: [[.command, .option], [.option], []] as [NSEvent.ModifierFlags])
    func bothSidebarModesRefuseAliasAndCopyDropsOnTrashEvenAfterTheKeysGoUp(_ keys: NSEvent.ModifierFlags) throws {
        let tree = try TestTree("a", "ab", "state/")
        let env = try Environment(tree)
        let sidebar = SidebarViewController(services: env.services)
        _ = sidebar.view
        let folders = try #require(sidebar.children.compactMap { $0 as? FolderTreeController }.first)
        let trash = SidebarItem(title: "Trash", target: .folder(Trash.home), symbol: "trash")
        let node = FolderNode(url: Trash.home, title: "Trash", kind: .trash)
        let outline = NSOutlineView(), on = NSOutlineViewDropOnItemIndex
        folders.onTrash = { _ in Issue.record("An alias or copy request reached Trash") }
        let before = tree.snapshot()
        for isTree in [false, true] {
            let drag = keys.isEmpty ? FileDrag([tree.url("a")], offering: .copy)
                : FileDrag([tree.url("a")], from: FileOutlineView(copies: env.services.copies))
            func hover() -> NSDragOperation {
                if isTree { return folders.outlineView(outline, validateDrop: drag, proposedItem: node, proposedChildIndex: on) }
                return sidebar.outlineView(outline, validateDrop: drag, proposedItem: trash, proposedChildIndex: on)
            }
            if !keys.isEmpty { #expect(hover() == .delete) }
            drag.dragModifiers = keys
            #expect(hover().isEmpty)
            drag.isButtonDown = false
            drag.dragModifiers = []
            if isTree {
                #expect(!folders.outlineView(outline, acceptDrop: drag, item: node, childIndex: on))
            } else {
                #expect(!sidebar.outlineView(outline, acceptDrop: drag, item: trash, childIndex: on))
            }
        }
        #expect(env.history.entries.isEmpty && env.queue.jobs.isEmpty)
        #expect(tree.snapshot() == before)
    }

    @Test func bothSidebarModesCopyPromisedFilesIntoTheirFolderAndNeverTrashThem() async throws {
        let tree = try TestTree("places/", "folders/", "state/")
        let env = try Environment(tree)
        let sidebar = SidebarViewController(services: env.services)
        _ = sidebar.view
        let folderTree = try #require(sidebar.children.compactMap { $0 as? FolderTreeController }.first)
        let outline = NSOutlineView()
        let place = SidebarItem(title: "places", target: .folder(tree.url("places")), symbol: "folder")
        let node = FolderNode(url: tree.url("folders"), title: "folders")
        let trash = SidebarItem(title: "Trash", target: .folder(Trash.home), symbol: "trash")
        let trashNode = FolderNode(url: Trash.home, title: "Trash", kind: .trash)
        let drags = (0..<4).map { _ in FileDrag(promising: ["a.txt": "promised"]) }
        // Moving over a folder says a copy; over the Trash it says nothing, and nothing is trashed.
        let validations = [
            sidebar.outlineView(outline, validateDrop: drags[0], proposedItem: place, proposedChildIndex: NSOutlineViewDropOnItemIndex),
            folderTree.outlineView(outline, validateDrop: drags[1], proposedItem: node, proposedChildIndex: NSOutlineViewDropOnItemIndex),
            sidebar.outlineView(outline, validateDrop: drags[0], proposedItem: trash, proposedChildIndex: NSOutlineViewDropOnItemIndex),
            folderTree.outlineView(outline, validateDrop: drags[1], proposedItem: trashNode, proposedChildIndex: NSOutlineViewDropOnItemIndex)]
        #expect(validations == [.copy, .copy, [], []])
        #expect(!sidebar.outlineView(outline, acceptDrop: drags[0], item: trash, childIndex: NSOutlineViewDropOnItemIndex))
        #expect(!folderTree.outlineView(outline, acceptDrop: drags[1], item: trashNode, childIndex: NSOutlineViewDropOnItemIndex))
        for drag in drags[0...1] {
            for _ in 0..<500 where env.services.copies.promisedDrops.readyFolder(for: drag.draggingSequenceNumber) == nil { try await Task.sleep(for: .milliseconds(20)) }
        }
        let staged = try drags[0...1].map { try #require(env.services.copies.promisedDrops.readyFolder(for: $0.draggingSequenceNumber)) }
        defer { for folder in staged { try? FileManager.default.removeItem(at: folder) } }
        #expect(sidebar.outlineView(outline, acceptDrop: drags[0], item: place, childIndex: NSOutlineViewDropOnItemIndex))
        #expect(folderTree.outlineView(outline, acceptDrop: drags[1], item: node, childIndex: NSOutlineViewDropOnItemIndex))
        try await finishDrop(2, in: env.queue, tree: tree)
        #expect(env.queue.jobs.count == 2 && env.queue.jobs.allSatisfy { $0.state == .finished && $0.failureCount == 0 })
        #expect(try String(contentsOf: tree.url("places/a.txt"), encoding: .utf8) == "promised")
        #expect(try String(contentsOf: tree.url("folders/a.txt"), encoding: .utf8) == "promised")
        // Copied, so what was received stays where the copy can be retried from.
        #expect(try staged.map { try String(contentsOf: $0.appending(path: "a.txt"), encoding: .utf8) } == ["promised", "promised"])
        #expect(tree.snapshot() == ["folders/", "folders/a.txt", "places/", "places/a.txt", "state/", "state/Caches/", "state/history.sealed"])
    }

    private func dropBrowser(_ mode: BrowserViewMode, in tree: TestTree, services: BrowserServices) async throws -> BrowserViewController {
        let browser = BrowserViewController(services: services)
        browser.view.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        browser.setMode(mode, remember: false)
        browser.load(tree.url("shown"))
        try await waitForBrowser(browser)
        return browser
    }

    @Test func aRefusedMoveInColumnsNeverFallsBackToTheParentFolder() async throws {
        let tree = try TestTree("shown/inner/file", "shown/other", "state/")
        let env = try Environment(tree)
        let browser = try await dropBrowser(.columns, in: tree, services: env.services)
        defer { browser.stopBackgroundWork() }
        let columns = try #require(browser.presentations.columnController)
        let pane = try #require(Self.views(of: ColumnPane.self, in: columns.view).first { $0.isRoot })
        let row = try #require(pane.entries.firstIndex { $0.name == "inner" })
        let before = tree.snapshot()
        let drag = FileDrag([tree.url("shown/inner/file")], from: FileOutlineView(copies: env.services.copies), modifiers: .command)
        _ = pane.tableView(pane.tableView, validateDrop: drag, proposedRow: row, proposedDropOperation: .on)
        await DragFacts.of(drag).settled()
        let operation = pane.tableView(pane.tableView, validateDrop: drag, proposedRow: row, proposedDropOperation: .on)
        #expect(operation.isEmpty)
        #expect(env.queue.jobs.isEmpty)
        #expect(tree.snapshot() == before)
    }

    @Test func closingAPaneDiscardsAnUndecidedMove() async throws {
        let tree = try TestTree("file", "shown/inner/", "state/")
        let env = try Environment(tree)
        let browser = try await dropBrowser(.list, in: tree, services: env.services)
        let before = tree.snapshot()
        let drag = FileDrag([tree.url("file")], from: FileOutlineView(copies: env.services.copies), modifiers: .command)
        try #require(try drop(drag, onto: "inner", in: browser, mode: .list))
        browser.stopBackgroundWork()
        await browser.fileDrops.settled()
        await finishRelatedJobs(env.queue, tree: tree)
        #expect(env.queue.jobs.isEmpty && env.history.entries.isEmpty)
        #expect(tree.snapshot() == before)
        withExtendedLifetime(browser) {}
    }

    @Test func closingAWindowDiscardsBothSidebarModesPendingMoves() async throws {
        let tree = try TestTree("a", "b", "to/", "state/")
        let env = try Environment(tree)
        let window = makeWindow(tree.url("to"), services: env.services)
        defer { window.window?.contentViewController = nil }
        try await waitForBrowser(window.browser)
        let sidebar = window.split.sidebar
        let folders = try #require(sidebar.children.compactMap { $0 as? FolderTreeController }.first)
        let first = FileDrag([tree.url("a")], from: FileOutlineView(copies: env.services.copies), modifiers: .command)
        let second = FileDrag([tree.url("b")], from: FileOutlineView(copies: env.services.copies), modifiers: .command)
        let outline = NSOutlineView()
        let place = SidebarItem(title: "to", target: .folder(tree.url("to")), symbol: "folder")
        let node = FolderNode(url: tree.url("to"), title: "to")
        try #require(sidebar.outlineView(outline, acceptDrop: first, item: place, childIndex: NSOutlineViewDropOnItemIndex))
        try #require(folders.outlineView(outline, acceptDrop: second, item: node, childIndex: NSOutlineViewDropOnItemIndex))
        window.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: window.window))
        await sidebar.fileDrops.settled()
        await folders.fileDrops.settled()
        await finishRelatedJobs(env.queue, tree: tree)
        #expect(env.queue.jobs.isEmpty && env.history.entries.isEmpty)
        #expect(tree.text("a") == "a" && tree.text("b") == "b")
        #expect(TestTree.listing(of: tree.url("to")).isEmpty)
    }

    @Test(arguments: [false, true])
    func aMoveFromAPaneOrSidebarCannotAdoptAReplacementAfterHover(sidebar: Bool) async throws {
        let tree = try TestTree("a", "ab", "shown/inner/", "other/a", "state/")
        let env = try Environment(tree)
        let owner = makeWindow(tree.url("shown"), services: env.services)
        defer { owner.window?.contentViewController = nil }
        try await waitForBrowser(owner.browser)
        let file = tree.url("a"), target = tree.url("shown/inner")
        let drag = FileDrag([file], from: owner.browser.outlineView, modifiers: .command)
        let facts = DragFacts.of(drag)
        _ = FileDrop.operation([file], into: target, info: drag, copies: env.services.copies)
        await facts.settled()
        try #require(FileDrop.operation([file], into: target, info: drag, copies: env.services.copies) == .move)
        _ = DragFacts.of(FileDrag(tree.url("ab")))
        try FileManager.default.moveItem(at: file, to: tree.url("parked"))
        try Data("new".utf8).write(to: file)
        let before = tree.snapshot()
        drag.dragModifiers = []
        drag.isButtonDown = false
        if sidebar {
            let places = owner.split.sidebar
            let row = SidebarItem(title: "inner", target: .folder(target), symbol: "folder")
            try #require(places.outlineView(places.outline, acceptDrop: drag, item: row, childIndex: NSOutlineViewDropOnItemIndex))
            await places.fileDrops.settled()
        } else {
            try #require(try drop(drag, onto: "inner", in: owner.browser, mode: .list))
            await owner.browser.fileDrops.settled()
        }
        let job = try #require(env.queue.jobs.first as? TransferJob)
        await job.finished()
        #expect(job.failures.count == 1 && job.createdItems.isEmpty && env.history.entries.isEmpty)
        #expect(tree.text("a") == "new" && tree.text("parked") == "a")
        #expect(tree.snapshot() == before)
    }

    @Test(arguments: [false, true], ["file", "folder", "link"])
    func aDropNeverUsesAReplacementFileOrFolderAfterPreview(alias: Bool, replaced: String) async throws {
        let tree = try TestTree("a", "ab", "target/keep", "other/keep", "link -> target", "state/")
        let env = try Environment(tree)
        let services = env.services, copies = services.copies
        let source = tree.url("a"), folder = tree.url(replaced == "link" ? "link" : "target")
        let sidebar = SidebarViewController(services: services)
        _ = sidebar.view
        let place = SidebarItem(title: "Destination", target: .folder(folder), symbol: "folder")
        let drag = FileDrag([source], from: FileOutlineView(copies: copies), modifiers: alias ? [.command, .option] : .command)
        let proposal = FileDrop([source], into: folder, info: drag, copies: copies)
        try #require(await proposal.decided(using: DragFacts.of(drag)) == (alias ? .link : .move))
        let original = replaced == "file" ? source : folder
        try FileManager.default.moveItem(at: original, to: tree.url("parked"))
        if replaced == "file" { try Data("new".utf8).write(to: source) }
        else if replaced == "link" { try tree.add(["link -> other"]) }
        else { try tree.add(["target/new"]) }
        let before = tree.snapshot()
        drag.isButtonDown = false
        drag.dragModifiers = []
        try #require(sidebar.outlineView(sidebar.outline, acceptDrop: drag, item: place, childIndex: NSOutlineViewDropOnItemIndex))
        await sidebar.fileDrops.settled()
        await finishRelatedJobs(env.queue, tree: tree)
        #expect(env.history.entries.isEmpty)
        #expect(tree.snapshot() == before)
        #expect(tree.text("a") == (replaced == "file" ? "new" : "a"))
        #expect(tree.text("ab") == "ab" && tree.text("other/keep") == "other/keep")
    }

    @Test func commandDropKeepsItsMoveAndUndoAcrossDisksInEveryReceivingView() async throws {
        let volume = try await ScratchVolume.make()
        for (index, mode) in [BrowserViewMode.list, .grid, .columns, .gallery].enumerated() {
            let source = volume.url("source-\(index)")
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
            let file = source.appending(path: "a.txt")
            try Data("selected".utf8).write(to: file)
            try Data("sibling".utf8).write(to: source.appending(path: "ab.txt"))
            let tree = try TestTree("shown/inner/", "shown/inner b/a.txt", "state/")
            let env = try Environment(tree)
            let browser = try await dropBrowser(mode, in: tree, services: env.services)
            defer { browser.stopBackgroundWork() }
            let drag = FileDrag([file], from: FileOutlineView(copies: env.services.copies), modifiers: .command)
            try #require(try drop(drag, onto: "inner", in: browser, mode: mode))
            // Drop acceptance returns to AppKit before the file system answers.
            drag.dragModifiers = []
            await browser.fileDrops.settled()
            await finishRelatedJobs(env.queue, tree: tree, volume: volume)
            let job = try #require(env.queue.jobs.first as? TransferJob)
            try #require(job.mode == .move && job.state == .finished && job.failures.isEmpty, "\(mode)")
            #expect(env.queue.jobs.count == 1 && env.history.entries.count == 1)
            #expect(TestTree.listing(of: source) == ["ab.txt"])
            #expect(tree.text("shown/inner/a.txt") == "selected")
            #expect(tree.snapshot() == ["shown/", "shown/inner b/", "shown/inner b/a.txt", "shown/inner/",
                                         "shown/inner/a.txt", "state/", "state/Caches/", "state/history.sealed"])
            let entry = try #require(env.history.entries.first)
            try await env.history.undo(entry, undoManager: nil)
            await finishRelatedJobs(env.queue, tree: tree, volume: volume)
            #expect(try String(contentsOf: file, encoding: .utf8) == "selected")
            #expect(try String(contentsOf: source.appending(path: "ab.txt"), encoding: .utf8) == "sibling")
            #expect(TestTree.listing(of: source) == ["a.txt", "ab.txt"])
            #expect(tree.text("shown/inner b/a.txt") == "shown/inner b/a.txt")
            #expect(tree.snapshot() == ["shown/", "shown/inner b/", "shown/inner b/a.txt", "shown/inner/",
                                         "state/", "state/Caches/", "state/history.sealed"])
        }
        await volume.eject()
    }

    /// Command and Option held on release make an alias of each outermost dragged item in every view, a deeper column
    /// included, through the window's own History. Nothing is copied or moved, and Undo leaves the look-alike alone.
    @Test func commandOptionDropMakesOnlyAliasesInEveryReceivingView() async throws {
        for mode in [BrowserViewMode.list, .grid, .columns, .gallery] {
            let tree = try TestTree("a/in.txt", "ab.txt", "shown/inner/deep/", "shown/inner b/a", "state/")
            let env = try Environment(tree)
            let browser = try await dropBrowser(mode, in: tree, services: env.services)
            defer { browser.stopBackgroundWork() }
            var targets = [("inner", "shown/inner"), (nil, "shown")] as [(String?, String)]
            if mode == .columns { targets.append(("deep", "shown/inner/deep")) }
            for (count, (onto, folder)) in targets.enumerated() {
                let before = tree.snapshot().filter { !$0.hasPrefix("state") }
                let drag = FileDrag([tree.url("a/in.txt"), tree.url("a")], offering: [.copy, .generic], modifiers: [.command, .option])
                let accepted = onto == "deep" ? try await dropInDeeperColumn(drag, onto: "deep", in: browser, below: tree.url("shown/inner"))
                    : try drop(drag, onto: onto, in: browser, mode: mode)
                #expect(accepted, "\(mode)")
                // Drop acceptance returns to AppKit before the file system answers.
                drag.dragModifiers = []
                await browser.fileDrops.settled()
                await browser.commandWork?.value
                let alias = tree.url(folder + "/a")
                #expect(env.queue.jobs.isEmpty && env.history.entries.count == count + 1, "\(mode)")
                #expect(tree.snapshot().filter { !$0.hasPrefix("state") } == (before + [folder + "/a"]).sorted(), "\(mode)")
                #expect(try URL(resolvingAliasFileAt: alias, options: .withoutUI).fileViewKey == tree.url("a").fileViewKey)
                let identity = try #require(FileIdentity.read(alias.path))
                defer { TestTree.removeFromTrash(matching: [identity]) }
                try await env.history.undo(try #require(env.history.entries.last), undoManager: nil)
                #expect(tree.snapshot().filter { !$0.hasPrefix("state") } == before, "\(mode)")
            }
            #expect(tree.text("shown/inner b/a") == "shown/inner b/a" && tree.text("a/in.txt") == "a/in.txt")
        }
    }

    private func dropInDeeperColumn(_ drag: FileDrag, onto name: String, in browser: BrowserViewController, below folder: URL) async throws -> Bool {
        let columns = try #require(browser.presentations.columnController)
        columns.select([folder], scroll: false)
        func deeper() -> ColumnPane? {
            Self.views(of: ColumnPane.self, in: columns.view).first {
                PathSpelling.short($0.folder) == PathSpelling.short(folder) && $0.entries.contains { $0.name == name }
            }
        }
        for _ in 0..<500 where deeper() == nil { try await Task.sleep(for: .milliseconds(10)) }
        let pane = try #require(deeper())
        let row = try #require(pane.entries.firstIndex { $0.name == name })
        return pane.tableView(pane.tableView, acceptDrop: drag, row: row, dropOperation: .on)
    }

    @Test func aRefusedAliasDropChangesNothingInAnyView() async throws {
        for mode in [BrowserViewMode.list, .grid, .columns, .gallery] {
            let tree = try TestTree("a.txt", "shown/inner/", "state/")
            let locked = tree.url("shown/inner").path
            try #require(chmod(locked, 0o555) == 0)
            defer { chmod(locked, 0o755) }
            let env = try Environment(tree)
            let browser = try await dropBrowser(mode, in: tree, services: env.services)
            defer { browser.stopBackgroundWork() }
            let drag = FileDrag([tree.url("a.txt")], offering: [.copy, .generic], modifiers: [.command, .option])
            _ = try drop(drag, onto: "inner", in: browser, mode: mode)
            await browser.fileDrops.settled()
            await browser.commandWork?.value
            await finishRelatedJobs(env.queue, tree: tree)
            #expect(env.queue.jobs.isEmpty && env.history.entries.isEmpty)
            #expect(tree.snapshot().filter { !$0.hasPrefix("state") } == ["a.txt", "shown/", "shown/inner/"], "\(mode)")
        }
    }

    /// Both sidebars make aliases in a folder they show. Between favorites, the same keys and the same link operation
    /// still only add the folder there.
    @Test func bothSidebarModesMakeAliasesAndFavoritesStayFavorites() async throws {
        let tree = try TestTree("a/", "places/", "folders/", "state/")
        let env = try Environment(tree)
        env.preferences.favoritePaths = [tree.url("places").path]
        let sidebar = SidebarViewController(services: env.services)
        _ = sidebar.view
        let folderTree = try #require(sidebar.children.compactMap { $0 as? FolderTreeController }.first)
        let outline = NSOutlineView(), on = NSOutlineViewDropOnItemIndex
        let place = SidebarItem(title: "places", target: .folder(tree.url("places")), symbol: "folder")
        let node = FolderNode(url: tree.url("folders"), title: "folders")
        func drag() -> FileDrag { FileDrag([tree.url("a")], offering: [.copy, .generic], modifiers: [.command, .option]) }
        func made() -> [String] { tree.snapshot().filter { !$0.hasPrefix("state") } }

        let favorites = try #require(sidebar.sections.first { $0.id == "favorites" })
        let pinned = drag()
        _ = sidebar.outlineView(sidebar.outline, validateDrop: pinned, proposedItem: favorites, proposedChildIndex: favorites.items.count)
        await DragFacts.of(pinned).settled()
        #expect(sidebar.outlineView(sidebar.outline, validateDrop: pinned, proposedItem: favorites, proposedChildIndex: favorites.items.count) == .link)
        #expect(sidebar.outlineView(sidebar.outline, acceptDrop: pinned, item: favorites, childIndex: favorites.items.count))
        for _ in 0..<500 where env.preferences.favoritePaths?.count != 2 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(env.preferences.favoritePaths?.map { URL(filePath: $0).lastPathComponent } == ["places", "a"])
        #expect(env.history.entries.isEmpty && made() == ["a/", "folders/", "places/"])

        #expect(sidebar.outlineView(outline, validateDrop: drag(), proposedItem: place, proposedChildIndex: on) == .link)
        #expect(folderTree.outlineView(outline, validateDrop: drag(), proposedItem: node, proposedChildIndex: on) == .link)
        try #require(sidebar.outlineView(outline, acceptDrop: drag(), item: place, childIndex: on))
        try #require(folderTree.outlineView(outline, acceptDrop: drag(), item: node, childIndex: on))
        await sidebar.fileDrops.settled()
        await folderTree.fileDrops.settled()
        #expect(env.history.entries.count == 2 && env.queue.jobs.isEmpty)
        #expect(made() == ["a/", "folders/", "folders/a", "places/", "places/a"])
        for path in ["folders/a", "places/a"] {
            #expect(try URL(resolvingAliasFileAt: tree.url(path), options: .withoutUI).fileViewKey == tree.url("a").fileViewKey)
        }
        #expect(env.preferences.favoritePaths?.count == 2)
    }

    /// Every view hands a drop to its window's queue for exactly the folder it landed on: a folder item, or the
    /// background of the folder shown, never the look-alike folder beside it.
    @Test func everyViewDropsIntoExactlyTheFolderItLandedOn() async throws {
        for mode in [BrowserViewMode.list, .grid, .columns, .gallery] {
            let tree = try TestTree("a.txt", "shown/", "shown/inner/", "shown/inner b/", "state/")
            let env = try Environment(tree)
            let browser = try await dropBrowser(mode, in: tree, services: env.services)
            defer { browser.stopBackgroundWork() }
            let drag = FileDrag(tree.url("a.txt"))
            // Each drop lands before the next is made: one in the wrong folder would meet the next as a conflict, which
            // asks in a window of its own.
            for (onto, landed, file) in [("inner", 1, "shown/inner/a.txt"), (nil, 2, "shown/a.txt")] as [(String?, Int, String)] {
                #expect(try drop(drag, onto: onto, in: browser, mode: mode), "\(mode)")
                await browser.fileDrops.settled()
                await finishRelatedJobs(env.queue, tree: tree)
                try #require(env.queue.jobs.count == landed)
                try #require(tree.text(file) == "a.txt", "\(mode): \(file)")
            }
            #expect(env.queue.jobs.count == 2 && env.queue.jobs.allSatisfy { $0.state == .finished }, "\(mode)")
            #expect(tree.snapshot() == ["a.txt", "shown/", "shown/a.txt", "shown/inner b/", "shown/inner/", "shown/inner/a.txt",
                                        "state/", "state/Caches/", "state/history.sealed"], "\(mode)")
            withExtendedLifetime(env) {}
        }
    }

    /// What an app drags without having written it yet (BetterZip's archive items) lands in exactly the folder it was
    /// dropped on, in every view, as a copy through the window's queue.
    @Test func aRefusedPromisedDropNeverFallsBackToTheParentFolder() async throws {
        let env = try IndependentEnvironment()
        try env.state.add(["containers/"])
        let browser = BrowserViewController(services: env.services)
        defer { browser.stopBackgroundWork(); withExtendedLifetime(env) {} }
        browser.view.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        browser.load(env.state.root)
        try await waitForBrowser(browser)
        let target = env.services.copies.containerCopies.root
        let drag = FileDrag(promising: ["a.txt": "promised"])
        let copies = env.services.copies
        try #require(FileDrop.promisedOperation(into: target, mask: .copy, copies: copies).isEmpty)
        try #require(FileDrop.promisedOperation(into: env.state.root, mask: .copy, copies: copies) == .copy)
        browser.setMode(.grid, remember: false)
        let grid = try #require(browser.presentations.gridController)
        let index = try #require(grid.entries.firstIndex { $0.name == "containers" })
        var proposed = IndexPath(item: index, section: 0) as NSIndexPath
        var operation = NSCollectionView.DropOperation.on
        #expect(grid.validateDrop(drag, proposedIndexPath: &proposed, dropOperation: &operation).isEmpty)
        #expect(operation == .on)
        browser.setMode(.columns, remember: false)
        let columns = try #require(browser.presentations.columnController)
        let root = try #require(Self.views(of: ColumnPane.self, in: columns.view).first { $0.isRoot })
        let row = try #require(root.entries.firstIndex { $0.name == "containers" })
        #expect(root.tableView(root.tableView, validateDrop: drag, proposedRow: row, proposedDropOperation: .on).isEmpty)
        #expect(env.services.transfers.jobs.isEmpty)
    }

    @Test func everyViewDropsPromisedFilesIntoExactlyTheFolderItLandedOn() async throws {
        for mode in [BrowserViewMode.list, .grid, .columns, .gallery] {
            let tree = try TestTree("shown/", "shown/inner/", "shown/inner b/", "state/")
            let env = try Environment(tree)
            let browser = try await dropBrowser(mode, in: tree, services: env.services)
            defer { browser.stopBackgroundWork() }
            for (onto, landed, file) in [("inner", 1, "shown/inner/a.txt"), (nil, 2, "shown/a.txt")] as [(String?, Int, String)] {
                let drag = FileDrag(promising: ["a.txt": "promised"])
                // What the drag's moves over the folder start, so the folder is there when it's dropped.
                #expect(FileDrop.operation([], into: tree.url("shown"), info: drag, copies: env.services.copies) == .copy, "\(mode)")
                for _ in 0..<500 where env.services.copies.promisedDrops.readyFolder(for: drag.draggingSequenceNumber) == nil {
                    try await Task.sleep(for: .milliseconds(20))
                }
                let staged = try #require(env.services.copies.promisedDrops.readyFolder(for: drag.draggingSequenceNumber), "\(mode)")
                defer { try? FileManager.default.removeItem(at: staged) }
                #expect(try drop(drag, onto: onto, in: browser, mode: mode), "\(mode)")
                try await finishDrop(landed, in: env.queue, tree: tree)
                try #require(try String(contentsOf: tree.url(file), encoding: .utf8) == "promised", "\(mode): \(file)")
                #expect(try String(contentsOf: staged.appending(path: "a.txt"), encoding: .utf8) == "promised", "\(mode)")
            }
            #expect(env.queue.jobs.count == 2 && env.queue.jobs.allSatisfy { $0.state == .finished && $0.failureCount == 0 }, "\(mode)")
            #expect(tree.snapshot() == ["shown/", "shown/a.txt", "shown/inner b/", "shown/inner/", "shown/inner/a.txt",
                                        "state/", "state/Caches/", "state/history.sealed"], "\(mode)")
            withExtendedLifetime(env) {}
        }
    }

    /// Drops `drag` through `mode`'s own handler: on the folder named `onto`, or on the background of the folder shown.
    private func drop(_ drag: FileDrag, onto name: String?, in browser: BrowserViewController, mode: BrowserViewMode) throws -> Bool {
        switch mode {
        case .list:
            let node = try name.map { name in try #require(browser.allRows.first { $0.url.lastPathComponent == name }) }
            return browser.outlineView(browser.outlineView, acceptDrop: drag, item: node, childIndex: NSOutlineViewDropOnItemIndex)
        case .grid:
            let grid = try #require(browser.presentations.gridController)
            let index = try name.map { name in try #require(grid.entries.firstIndex { $0.name == name }) }
            return grid.collectionView(grid.collectionView, acceptDrop: drag, indexPath: IndexPath(item: index ?? 0, section: 0),
                                       dropOperation: index == nil ? .before : .on)
        case .columns:
            let columns = try #require(browser.presentations.columnController)
            let pane = try #require(Self.views(of: ColumnPane.self, in: columns.view).first { $0.isRoot })
            let row = try name.map { name in try #require(pane.entries.firstIndex { $0.name == name }) }
            return pane.tableView(pane.tableView, acceptDrop: drag, row: row ?? -1, dropOperation: .on)
        case .gallery:
            let gallery = try #require(browser.presentations.galleryController)
            guard let name else { return try #require(gallery.view as? GalleryRootView).performDragOperation(drag) }
            let index = try #require(gallery.entries.firstIndex { $0.name == name })
            return gallery.collectionView(gallery.strip, acceptDrop: drag, indexPath: IndexPath(item: index, section: 0), dropOperation: .on)
        default:
            return false
        }
    }

    private static func views<View: NSView>(of type: View.Type, in root: NSView) -> [View] {
        root.subviews.flatMap { ([$0 as? View].compactMap { $0 }) + views(of: type, in: $0) }
    }

    @Test func completedTransfersDoNotKeepClosedPanesAlive() async throws {
        let tree = try TestTree("left/a.txt", "right/", "state/")
        let env = try Environment(tree)
        let services = env.services
        let controller = makeWindow(tree.url("left"), second: tree.url("right"), services: services)
        defer { controller.window?.contentViewController = nil }
        var other = controller.otherBrowser
        weak let closedBrowser = other
        try await waitForBrowser(controller.browser)
        try await waitForBrowser(try #require(other))
        controller.browser.setMode(.list, remember: false)
        controller.browser.select([tree.url("left/a.txt")])
        controller.copyToOtherPane(nil)
        await finishRelatedJobs(env.queue, tree: tree)
        other = nil
        controller.toggleDualPane(at: nil)
        let deadline = ContinuousClock.now + .seconds(10)
        while closedBrowser != nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(closedBrowser == nil)
        #expect(env.queue.jobs.count == 1 && env.queue.jobs.first?.state == .finished)
        #expect(tree.snapshot() == ["left/", "left/a.txt", "right/", "right/a.txt", "state/", "state/Caches/", "state/history.sealed"])
    }

    @Test func fetchJobsReleaseTheirContinuationWhenFinishedOrCancelled() async throws {
        let tree = try TestTree("state/")
        let env = try Environment(tree)
        let services = env.services
        for cancelled in [false, true] {
            var browser: BrowserViewController? = BrowserViewController(services: services)
            weak var heldBrowser: BrowserViewController?
            heldBrowser = browser
            var calls = 0
            let job = fetchHolding(try #require(browser)) { calls += 1 }
            browser = nil
            if cancelled { job.cancel() }
            env.queue.add(job)
            await job.finished()
            let deadline = ContinuousClock.now + .seconds(10)
            while heldBrowser != nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            #expect(heldBrowser == nil)
            #expect(calls == (cancelled ? 0 : 1))
            #expect(job.state == (cancelled ? .cancelled : .finished))
        }
        #expect(env.queue.jobs.count == 2 && !env.queue.hasActiveJobs)
        #expect(tree.snapshot() == ["state/", "state/Caches/"])
    }

    private func fetchHolding(_ browser: BrowserViewController, then: @escaping () -> Void) -> CopyFetchJob {
        CopyFetchJob([], copies: .live) {
            _ = browser.isLoaded
            then()
        }
    }

    private func makeWindow(_ location: URL, second: URL? = nil, services: BrowserServices) -> BrowserWindowController {
        _ = NSApplication.shared
        let controller = BrowserWindowController(location: location, secondPane: second, services: services)
        controller.split.splitView.autosaveName = nil
        controller.window?.setFrameAutosaveName("")
        return controller
    }

    private func waitForBrowser(_ browser: BrowserViewController) async throws {
        await browser.directoryReads.task?.value
        try #require(browser.isLoaded && !browser.isLoadingFolder, "The private browser did not apply its completed read.")
    }

    /// A promised drop returns to AppKit before the source has written the files.
    private func finishDrop(_ count: Int, in queue: TransferQueue, tree: TestTree, volume: ScratchVolume? = nil) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while queue.jobs.count < count && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        await finishRelatedJobs(queue, tree: tree, volume: volume)
        try #require(queue.jobs.count == count)
    }

    /// Also drain a misrouted job when deliberately breaking queue ownership in a mutation test.
    private func finishRelatedJobs(_ queue: TransferQueue, tree: TestTree, volume: ScratchVolume? = nil) async {
        await FileOps.undoWork?.value
        for job in queue.jobs { await job.finished() }
        let roots = ([tree.root] + (volume.map { [$0.root] } ?? [])).map { $0.standardizedFileURL.path + "/" }
        for job in TransferQueue.shared.jobs.compactMap({ $0 as? TransferJob }) {
            if job.sources.contains(where: { source in roots.contains { source.standardizedFileURL.path.hasPrefix($0) } }) {
                await job.finished()
            }
        }
    }
}
