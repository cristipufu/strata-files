import AppKit
import Foundation
import Synchronization
import Testing
@testable import Strata
@testable import StrataFiles
@testable import StrataModel
@testable import StrataQueue

/// What a drop with Command and Option held makes: Finder aliases of exactly the dropped items, under free names.
struct AliasDropTests {
    private func undoManager() -> UndoManager {
        let undo = UndoManager()
        undo.groupsByEvent = false
        return undo
    }

    private func made(_ sources: [String], in folder: String, _ tree: TestTree, _ env: IndependentEnvironment,
                      undo: UndoManager? = nil) async throws -> [URL] {
        undo?.beginUndoGrouping()
        defer { undo?.endUndoGrouping() }
        return try await env.services.files.makeAliases(of: sources.map { tree.url($0) }, in: tree.url(folder), undo: undo)
    }

    private func original(_ alias: URL) throws -> String {
        try #require(alias.resourceValues(forKeys: [.isAliasFileKey]).isAliasFile == true, "\(alias.path)")
        return try URL(resolvingAliasFileAt: alias, options: .withoutUI).lexicallyStandardized.path
    }

    @Test func anAliasIsNamedAsFinderNamesItAndNeverTakesATakenName() async throws {
        let tree = try TestTree("a.txt", "ab.txt", "v1.2/in.txt", "App.app/x", "other/a.txt", "to/a.txt", "to/App.app/y",
                                "to/v1.2 -> nowhere", "free/")
        let env = try IndependentEnvironment()
        let before = tree.snapshot()
        let beside = try await made(["a.txt", "v1.2"], in: "", tree, env) + made(["a.txt"], in: "", tree, env)
        #expect(beside.map(\.lastPathComponent) == ["a.txt alias", "v1.2 alias", "a.txt alias 2"])
        // Taken by a file, a folder and a dangling link, and by an item of the same drop.
        let elsewhere = try await made(["a.txt", "other/a.txt", "v1.2", "App.app"], in: "to", tree, env)
        #expect(elsewhere.map(\.lastPathComponent) == ["a 2.txt", "a 3.txt", "v1.2 2", "App 2.app"])
        let free = try await made(["a.txt"], in: "free", tree, env)
        #expect(free.map(\.lastPathComponent) == ["a.txt"])
        #expect(try (beside + elsewhere + free).map(original) == ["a.txt", "v1.2", "a.txt", "a.txt", "other/a.txt", "v1.2", "App.app", "a.txt"]
            .map { tree.url($0).lexicallyStandardized.path })
        #expect(tree.snapshot() == (before + ["a.txt alias", "v1.2 alias", "a.txt alias 2", "to/a 2.txt", "to/a 3.txt", "to/v1.2 2",
                                              "to/App 2.app", "free/a.txt"]).sorted())
        #expect(tree.text("to/a.txt") == "to/a.txt" && tree.text("a.txt") == "a.txt" && tree.text("other/a.txt") == "other/a.txt")
        withExtendedLifetime(env) {}
    }

    /// The folder the item is in, however the drop spells it.
    @Test func theItemsOwnFolderIsRecognizedThroughALink() async throws {
        let tree = try TestTree("dir/a.txt", "link -> dir")
        let env = try IndependentEnvironment()
        #expect(try await made(["dir/a.txt"], in: "link", tree, env).map(\.lastPathComponent) == ["a.txt alias"])
        #expect(tree.snapshot() == ["dir/", "dir/a.txt", "dir/a.txt alias", "link -> dir"])
        withExtendedLifetime(env) {}
    }

    @Test(arguments: ["APFS", "ExFAT"])
    func anAliasOnAnotherDiskIsCompleteAndNeverReplacesAFile(_ format: String) async throws {
        let tree = try TestTree("a.txt", "ab.txt")
        let env = try IndependentEnvironment()
        let volume = try await ScratchVolume.make(fileSystem: format)
        let folder = volume.url("target")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let existing = folder.appending(path: "a.txt")
        try Data("keep".utf8).write(to: existing)
        let aliases = try await env.services.files.makeAliases(of: [tree.url("a.txt")], in: folder, undo: nil)
        let alias = try #require(aliases.first)
        #expect(alias.lastPathComponent == "a 2.txt")
        #expect(try original(alias) == tree.url("a.txt").lexicallyStandardized.path)
        #expect(try String(contentsOf: existing, encoding: .utf8) == "keep")
        #expect(TestTree.listing(of: folder).filter { !$0.hasPrefix("._") } == ["a 2.txt", "a.txt"])
        let history = env.services.files.history
        #expect(await history.canUndo(try #require(history.entries.first)))
        #expect(tree.snapshot() == ["a.txt", "ab.txt"])
        await volume.eject()
    }

    @Test func aCancelledAliasRequestDoesNotStartWriting() async throws {
        let tree = try TestTree("a", "to/")
        let env = try IndependentEnvironment()
        let work = Task { try await env.services.files.makeAliases(of: [tree.url("a")], in: tree.url("to"), undo: nil) }
        work.cancel()
        await #expect(throws: CancellationError.self) { try await work.value }
        #expect(env.services.files.history.entries.isEmpty)
        #expect(tree.snapshot() == ["a", "to/"])
    }

    /// macOS keeps the dropped link in the alias, but opening an alias goes on to where the link leads by then.
    @Test func anAliasOfALinkOpensWhatTheLinkLeadsTo() async throws {
        let tree = try TestTree("a/", "b/", "one.txt", "folder link -> a", "file link -> one.txt", "to/")
        let env = try IndependentEnvironment()
        let links = [URL(filePath: tree.url("folder link").path, directoryHint: .isDirectory), tree.url("file link")]
        let aliases = try await env.services.files.makeAliases(of: links, in: tree.url("to"), undo: nil)
        try #require(aliases.map(\.lastPathComponent) == ["folder link", "file link"])
        #expect(try aliases.map(original) == ["a", "one.txt"].map { tree.url($0).lexicallyStandardized.path })
        let bookmark = try URL.bookmarkData(withContentsOf: aliases[0])
        var stale = false
        let named = try URL(resolvingBookmarkData: bookmark, options: .withoutUI, relativeTo: nil, bookmarkDataIsStale: &stale)
        #expect(named.lastPathComponent == "folder link")
        try FileManager.default.removeItem(at: tree.url("folder link"))
        try tree.add(["folder link -> b"])
        #expect(try original(aliases[0]) == tree.url("b").lexicallyStandardized.path)
        #expect(tree.snapshot() == ["a/", "b/", "file link -> one.txt", "folder link -> b", "one.txt", "to/", "to/file link", "to/folder link"])
        withExtendedLifetime(env) {}
    }

    @Test func aMissingItemOrACopyRefusesTheWholeDropBeforeAnythingIsMade() async throws {
        let tree = try TestTree("a.txt", "to/")
        let env = try IndependentEnvironment()
        try env.state.add(["containers/c/x.txt"])
        let held = env.state.url("containers/c/x.txt"), before = env.state.snapshot()
        let files = env.services.files
        await #expect(throws: (any Error).self) { try await files.makeAliases(of: [tree.url("a.txt"), tree.url("gone")], in: tree.url("to"), undo: nil) }
        await #expect(throws: (any Error).self) { try await files.makeAliases(of: [tree.url("a.txt"), held], in: tree.url("to"), undo: nil) }
        await #expect(throws: (any Error).self) {
            try await files.makeAliases(of: [tree.url("a.txt")], in: held.deletingLastPathComponent(), undo: nil)
        }
        #expect(files.history.entries.isEmpty)
        #expect(tree.snapshot() == ["a.txt", "to/"])
        #expect(env.state.snapshot().filter { $0.hasPrefix("containers") } == before.filter { $0.hasPrefix("containers") })
    }

    @Test func aliasCreationChecksTheResolvedProviderPathsAgain() async throws {
        let env = try IndependentEnvironment()
        try env.state.add(["containers/c/x.txt"])
        let cache = env.state.url("containers/c")
        let tree = try TestTree("a.txt", "to/", "through -> \(cache.path)")
        let before = tree.snapshot(), cached = TestTree.listing(of: cache)
        await #expect(throws: (any Error).self) { try await made(["a.txt"], in: "through", tree, env) }
        await #expect(throws: (any Error).self) { try await made(["a.txt", "through/x.txt"], in: "to", tree, env) }
        #expect(env.services.files.history.entries.isEmpty)
        #expect(tree.snapshot() == before)
        #expect(TestTree.listing(of: cache) == cached)
    }

    @Test func oneDropIsOneUndoAndRedoOfItsOwnAliases() async throws {
        let tree = try TestTree("a.txt", "b.txt", "to/a.txt", "to/keep.txt")
        let env = try IndependentEnvironment()
        let undo = undoManager(), before = tree.snapshot()
        let aliases = try await made(["a.txt", "b.txt"], in: "to", tree, env, undo: undo)
        let after = tree.snapshot()
        try #require(after == ["a.txt", "b.txt", "to/", "to/a 2.txt", "to/a.txt", "to/b.txt", "to/keep.txt"])
        var identities = aliases.compactMap { FileIdentity.read($0.path) }
        defer { TestTree.removeFromTrash(matching: identities) }
        let entry = try #require(env.services.files.history.entries.first)
        #expect(env.services.files.history.entries.count == 1 && entry.created == aliases.map(\.path))
        #expect(entry.displayName == undo.undoActionName && entry.displayName == String(localized: "Make Alias"))
        undo.undo()
        await FileOps.undoWork?.value
        #expect(tree.snapshot() == before)
        undo.redo()
        await FileOps.undoWork?.value
        #expect(tree.snapshot() == after)
        #expect(try aliases.map(original) == ["a.txt", "b.txt"].map { tree.url($0).lexicallyStandardized.path })
        identities += aliases.compactMap { FileIdentity.read($0.path) }
        try await env.services.files.history.undo(try #require(env.services.files.history.entries.first), undoManager: nil)
        #expect(tree.snapshot() == before)
        #expect(tree.text("to/a.txt") == "to/a.txt" && tree.text("a.txt") == "a.txt" && tree.text("b.txt") == "b.txt")
    }

    /// Whatever took an alias's name since stays, for Undo, Redo and History alike. As for a copy, Redo then brings the
    /// alias back under the next free name.
    @Test func undoAndRedoLeaveWhatTookAnAliasesPlaceAlone() async throws {
        let tree = try TestTree("a.txt", "b.txt", "to/", "parked/")
        let env = try IndependentEnvironment()
        let undo = undoManager()
        let aliases = try await made(["a.txt", "b.txt"], in: "to", tree, env, undo: undo)
        try #require(aliases.count == 2)
        let identities = aliases.compactMap { FileIdentity.read($0.path) }
        defer { TestTree.removeFromTrash(matching: identities) }
        try FileManager.default.moveItem(at: aliases[0], to: tree.url("parked/a.txt"))
        try Data("mine".utf8).write(to: aliases[0])
        undo.undo()
        await FileOps.undoWork?.value
        #expect(tree.snapshot() == ["a.txt", "b.txt", "parked/", "parked/a.txt", "to/", "to/a.txt"])
        #expect(tree.text("to/a.txt") == "mine")
        try Data("later".utf8).write(to: aliases[1])
        let history = env.services.files.history
        #expect(!(await history.canUndo(try #require(history.entries.first))))
        undo.redo()
        await FileOps.undoWork?.value
        #expect(tree.text("to/a.txt") == "mine" && tree.text("to/b.txt") == "later")
        #expect(tree.snapshot() == ["a.txt", "b.txt", "parked/", "parked/a.txt", "to/", "to/a.txt", "to/b 2.txt", "to/b.txt"])
        #expect(try original(tree.url("to/b 2.txt")) == tree.url("b.txt").lexicallyStandardized.path)
    }
}

extension TransferTests {
    @Test(arguments: [false, true])
    func aSidebarStoppedWhileLoggingAnAliasDoesNotPresentALateError(stop: Bool) async throws {
        let tree = try TestTree("a", "b", "to/", "other/b")
        var windows = BrowserWindows.headless
        var shown: [ObjectIdentifier] = []
        windows.sheet = { _, window, done in
            shown.append(ObjectIdentifier(window))
            done(.OK)
        }
        let env = try IndependentEnvironment(windows: windows)
        let owner = BrowserWindowController(location: tree.url("to"), services: env.services)
        defer { owner.close(); owner.window?.contentViewController = nil }
        let window = try #require(owner.window), view = try #require(window.contentView)
        try #require(FileAlerts.canStillAsk(in: window))
        let drops = owner.split.sidebar.fileDrops, history = env.services.files.history
        let token = NotificationCenter.default.addObserver(forName: .operationLogChanged, object: history, queue: nil) { _ in
            if stop { MainActor.assumeIsolated { drops.cancel() } }
        }
        defer { NotificationCenter.default.removeObserver(token) }
        let first = tree.url("to/a").path, second = tree.url("b"), parked = tree.url("parked")
        TransferEngine.hooks.afterLanding = { url in
            guard url.path == first else { return }
            do { try FileManager.default.moveItem(at: second, to: parked) }
            catch { Issue.record(error) }
        }
        defer { TransferEngine.hooks = .init() }
        let sources = [tree.url("a"), second]
        let drag = FileDrag(sources, from: owner.browser.outlineView, modifiers: [.command, .option])
        try #require(drops.accept(sources, into: SidebarFolder(tree.url("to")), info: drag, in: view))
        DragFacts.end(drag)
        await drops.settled()
        #expect(shown == (stop ? [] : [ObjectIdentifier(window)]))
        #expect(history.entries.count == 1 && history.entries.first?.created == [first])
        #expect(await history.canUndo(try #require(history.entries.first)))
        #expect(tree.text("parked") == "b" && tree.text("other/b") == "other/b")
        #expect(tree.snapshot() == ["a", "other/", "other/b", "parked", "to/", "to/a"])
    }

    @Test func replacingAnOriginalAfterPlanningStopsTheAliasBatch() async throws {
        let tree = try TestTree("a", "b", "to/", "other/b", "bb")
        let env = try IndependentEnvironment()
        let first = tree.url("to/a").path, second = tree.url("b"), parked = tree.url("parked")
        TransferEngine.hooks.afterLanding = { url in
            guard url.path == first else { return }
            do {
                try FileManager.default.moveItem(at: second, to: parked)
                try Data("replacement".utf8).write(to: second)
            } catch { Issue.record(error) }
        }
        defer { TransferEngine.hooks = .init() }
        await #expect(throws: FileIdentity.Mismatch.self) {
            try await env.services.files.makeAliases(of: [tree.url("a"), second], in: tree.url("to"), undo: nil)
        }
        #expect(env.services.files.history.entries.first?.created == [first])
        #expect(tree.text("b") == "replacement" && tree.text("parked") == "b")
        #expect(tree.snapshot() == ["a", "b", "bb", "other/", "other/b", "parked", "to/", "to/a"])
    }

    @Test func cancellationAfterOneAliasKeepsItsUndoAndStopsTheRest() async throws {
        let tree = try TestTree("a", "b", "to/")
        let env = try IndependentEnvironment()
        let first = tree.url("to/a").path
        TransferEngine.hooks.afterLanding = { url in
            guard url.path == first else { return }
            withUnsafeCurrentTask { $0?.cancel() }
        }
        defer { TransferEngine.hooks = .init() }
        let work = Task {
            try await env.services.files.makeAliases(of: [tree.url("a"), tree.url("b")], in: tree.url("to"), undo: nil)
        }
        await #expect(throws: CancellationError.self) { try await work.value }
        let history = env.services.files.history
        let entry = try #require(history.entries.first)
        #expect(history.entries.count == 1 && entry.created == [first])
        #expect(await history.canUndo(entry))
        #expect(tree.snapshot() == ["a", "b", "to/", "to/a"])
    }

    @Test func redirectingAnAliasDestinationCannotSendTheNextAliasElsewhere() async throws {
        let tree = try TestTree("a", "b", "to/", "other/keep", "link -> to")
        let env = try IndependentEnvironment()
        let link = tree.url("link"), other = tree.url("other"), first = tree.url("to/a").path
        TransferEngine.hooks.afterLanding = { url in
            guard url.path == first || url.path == link.appending(path: "a").path else { return }
            do {
                try FileManager.default.removeItem(at: link)
                try FileManager.default.createSymbolicLink(at: link, withDestinationURL: other)
            } catch { Issue.record(error) }
        }
        defer { TransferEngine.hooks = .init() }
        await #expect(throws: (any Error).self) {
            try await env.services.files.makeAliases(of: [tree.url("a"), tree.url("b")], in: link, undo: nil)
        }
        let history = env.services.files.history
        let entry = try #require(history.entries.first)
        #expect(entry.created == [first])
        #expect(await history.canUndo(entry))
        #expect(tree.snapshot() == ["a", "b", "link -> other", "other/", "other/keep", "to/", "to/a"])
    }

    @Test(arguments: [false, true])
    func aliasCleanupLeavesAnUnrelatedFileInItsWorkingFolder(another: Bool) async throws {
        let tree = try TestTree("a", "b", "to/")
        let env = try IndependentEnvironment()
        let folder = tree.url("to")
        let inserted = Mutex<URL?>(nil)
        TransferEngine.hooks.afterLanding = { url in
            guard url.path == folder.appending(path: "a").path else { return }
            do {
                let contents = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                let scratch = try #require(contents.first { $0.lastPathComponent.hasPrefix(".strata-") })
                let foreign = scratch.appending(path: "alias")
                try Data("keep me".utf8).write(to: foreign, options: .withoutOverwriting)
                inserted.withLock { $0 = foreign }
            } catch { Issue.record(error) }
        }
        defer { TransferEngine.hooks = .init() }
        if another {
            await #expect(throws: (any Error).self) {
                try await env.services.files.makeAliases(of: [tree.url("a"), tree.url("b")], in: folder, undo: nil)
            }
        } else {
            try await env.services.files.makeAliases(of: [tree.url("a")], in: folder, undo: nil)
        }
        let foreign = try #require(inserted.withLock { $0 })
        let relative = "to/" + foreign.deletingLastPathComponent().lastPathComponent + "/"
        #expect(tree.text(relative + "alias") == "keep me")
        #expect(tree.snapshot() == ["a", "b", "to/", relative, relative + "alias", "to/a"])
    }

    /// Something replacing an alias before History hears of it is never History's to undo, and a drop stopped halfway
    /// keeps, and can undo, the aliases it made.
    @Test func aliasesKeepTheIdentityTheyLandedWithAndAPartialDropIsRecorded() async throws {
        let tree = try TestTree("a.txt", "b.txt", "to/", "parked/")
        let env = try IndependentEnvironment()
        let undo = UndoManager()
        undo.groupsByEvent = false
        let folder = tree.url("to"), landed = folder.appending(path: "a.txt").path, parked = tree.url("parked/a.txt")
        let files = env.services.files
        TransferEngine.hooks.afterLanding = { url in
            guard url.path == landed else { return }
            try? FileManager.default.moveItem(at: url, to: parked)
            try? Data("mine".utf8).write(to: url)
        }
        defer { TransferEngine.hooks = .init() }
        undo.beginUndoGrouping()
        _ = try await files.makeAliases(of: [tree.url("a.txt")], in: folder, undo: undo)
        undo.endUndoGrouping()
        #expect(!(await files.history.canUndo(try #require(files.history.entries.first))))
        undo.undo()
        await FileOps.undoWork?.value
        #expect(tree.snapshot() == ["a.txt", "b.txt", "parked/", "parked/a.txt", "to/", "to/a.txt"])
        #expect(tree.text("to/a.txt") == "mine")

        let second = folder.appending(path: "b.txt").path
        TransferEngine.hooks.afterLanding = { url in
            guard url.path == second else { return }
            // The working folder goes, so the next alias can't be written.
            for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where name.hasPrefix(".strata-") {
                try? FileManager.default.removeItem(at: folder.appending(path: name))
            }
        }
        await #expect(throws: (any Error).self) {
            try await files.makeAliases(of: [tree.url("b.txt"), tree.url("a.txt")], in: folder, undo: nil)
        }
        #expect(files.history.entries.count == 2 && files.history.entries.last?.created == [second])
        #expect(tree.snapshot() == ["a.txt", "b.txt", "parked/", "parked/a.txt", "to/", "to/a.txt", "to/b.txt"])
        #expect(tree.text("to/a.txt") == "mine")
    }

    nonisolated enum Replacement: CaseIterable { case folderWithAnAlias, emptyFolder, linkToAFolder }

    /// The folder aliases are written in is known by the folder itself. Whatever takes its name between two aliases
    /// stops the drop and stays as it is, and so does what a link there leads to.
    @Test(arguments: Replacement.allCases)
    func aReplacedWorkingFolderStopsTheDropAndIsLeftAlone(_ replacement: Replacement) async throws {
        let tree = try TestTree("a.txt", "b.txt", "to/", "aside/", "theirs/alias")
        let env = try IndependentEnvironment()
        let folder = tree.url("to"), first = folder.appending(path: "a.txt").path
        let aside = tree.url("aside/ours"), theirs = tree.url("theirs")
        let replaced = Mutex<(name: String, identity: FileIdentity)?>(nil)
        TransferEngine.hooks.afterLanding = { url in
            guard url.path == first,
                  let name = (try? FileManager.default.contentsOfDirectory(atPath: folder.path))?.first(where: { $0.hasPrefix(".strata-") }) else { return }
            let working = folder.appending(path: name)
            try? FileManager.default.moveItem(at: working, to: aside)
            switch replacement {
            case .folderWithAnAlias:
                try? FileManager.default.createDirectory(at: working, withIntermediateDirectories: false)
                try? Data("theirs".utf8).write(to: working.appending(path: "alias"))
            case .emptyFolder:
                try? FileManager.default.createDirectory(at: working, withIntermediateDirectories: false)
            case .linkToAFolder:
                try? FileManager.default.createSymbolicLink(at: working, withDestinationURL: theirs)
            }
            replaced.withLock { $0 = FileIdentity.read(working.path).map { (name, $0) } }
        }
        defer { TransferEngine.hooks = .init() }
        await #expect(throws: (any Error).self) {
            try await env.services.files.makeAliases(of: [tree.url("a.txt"), tree.url("b.txt")], in: folder, undo: nil)
        }
        let (name, identity) = try #require(replaced.withLock { $0 })
        let kept = switch replacement {
        case .folderWithAnAlias: ["to/\(name)/", "to/\(name)/alias"]
        case .emptyFolder: ["to/\(name)/"]
        case .linkToAFolder: ["to/\(name) -> theirs"]
        }
        #expect(tree.snapshot() == (["a.txt", "aside/", "aside/ours/", "b.txt", "theirs/", "theirs/alias", "to/", "to/a.txt"] + kept).sorted())
        #expect(FileIdentity.read(folder.appending(path: name).path) == identity)
        #expect(tree.text("theirs/alias") == "theirs/alias")
        if replacement == .folderWithAnAlias { #expect(tree.text("to/\(name)/alias") == "theirs") }
        let history = env.services.files.history
        #expect(history.entries.count == 1 && history.entries.first?.created == [first])
        #expect(await history.canUndo(try #require(history.entries.first)))
    }
}
