import AppKit
import Foundation
import Testing
import os
@testable import Strata
@testable import StrataAI
@testable import StrataConnections
@testable import StrataDev
@testable import StrataFiles
@testable import StrataQueue
@testable import StrataModel
@testable import StrataSearch

/// Every view shares the same drop rules. Command requests a move across disks, Option requests
/// a copy and the source must offer the chosen operation.
struct DropTests {
    private let every = NSDragOperation.every

    @Test func endingADragReleasesItsPrivatePasteboardAndWriter() throws {
        weak var board: NSPasteboard?
        weak var writer: NSPasteboardItem?
        try autoreleasepool {
            let drag = FileDrag([])
            let item = NSPasteboardItem()
            item.setString("folder", forType: .string)
            drag.draggingPasteboard.clearContents()
            try #require(drag.draggingPasteboard.writeObjects([item]))
            board = drag.draggingPasteboard
            writer = item
        }
        #expect(board == nil)
        #expect(writer == nil)
    }

    @Test func cancellingAReceiverReleasesOnlyItsOwnUndecidedDrops() async throws {
        let tree = try TestTree("file", "target/")
        let source = tree.url("file"), target = tree.url("target")
        let drag = FileDrag([source], from: OfferingSource(.move), modifiers: .command)
        let request = FileDrop([source], into: target, info: drag, copies: .live)
        let started = OSAllocatedUnfairLock(initialState: false)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let facts = DragFacts(sequence: 11) { paths in
            if paths.contains(source.path) {
                started.withLock { $0 = true }
                release.wait()
            }
            return DragFacts.read(paths)
        }

        let cancelled = PendingFileDrops(), other = PendingFileDrops()
        var closed: PendingFileDrops? = PendingFileDrops()
        struct Capture {
            final class Token {}
            weak var token: Token?
        }
        var captures: [String: Capture] = [:]
        func retained() -> Set<String> { Set(captures.compactMap { $0.value.token == nil ? nil : $0.key }) }
        var delivered: [String] = []
        func submit(_ name: String, to receiver: PendingFileDrops) -> Task<Void, Never> {
            let token = Capture.Token()
            captures[name] = Capture(token: token)
            return receiver.accept(request, using: facts) { drop in
                withExtendedLifetime(token) { delivered.append(name) }
                #expect(drop.action == .move && drop.sources == [source] && drop.target == target)
            }
        }

        let first = submit("cancelled", to: cancelled)
        let second = submit("closed", to: try #require(closed))
        let active = submit("other", to: other)
        let deadline = ContinuousClock.now + .seconds(10)
        while !started.withLock({ $0 }) && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(started.withLock { $0 })
        #expect(retained() == ["cancelled", "closed", "other"])
        cancelled.cancel()
        closed = nil
        #expect(first.isCancelled && second.isCancelled && !active.isCancelled)
        #expect(retained() == ["other"])

        let newer = submit("newer", to: cancelled)
        release.signal()
        for task in [first, second, active, newer] { await task.value }
        #expect(delivered.sorted() == ["newer", "other"])
        #expect(retained().isEmpty)
        #expect(tree.snapshot() == ["file", "target/"])
    }

    @Test func anUnansweredDiskNeverAuthorizesAMove() async {
        let facts = DragFacts(sequence: 12) { _ in [:] }
        let source = URL(filePath: "/source/item", directoryHint: .notDirectory)
        let target = URL(filePath: "/target", directoryHint: .isDirectory)
        let drag = FileDrag([source], from: OfferingSource(every), modifiers: .command)
        let request = FileDrop([source], into: target, info: drag, copies: .live)
        let receiver = PendingFileDrops()
        let task = receiver.accept(request, using: facts) { _ in Issue.record("A missing disk answer authorized a transfer") }
        await task.value
    }

    @Test func commandMovesAcrossVolumesOnlyWhenTheSourceAllowsIt() async throws {
        let tree = try TestTree("file", "other/", "sibling")
        let volume = try await ScratchVolume.make()
        let source = tree.url("file"), target = volume.url("target")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        try #require(TransferEngine.device(source) != TransferEngine.device(target))

        func check(_ mask: NSDragOperation, _ modifiers: NSEvent.ModifierFlags, _ expected: NSDragOperation) async {
            let drag = FileDrag([source], from: OfferingSource(mask), modifiers: modifiers)
            let facts = DragFacts.of(drag)
            _ = FileDrop.operation([source], into: target, info: drag, copies: .live)
            await facts.settled()
            let hover = FileDrop.operation([source], into: target, info: drag, copies: .live)
            let drop = FileDrop([source], into: target, info: drag, copies: .live)
            let context = "mask \(mask.rawValue), modifiers \(modifiers.rawValue)"
            #expect(hover == expected, "\(context)")
            #expect(await drop.decided(using: facts) == expected, "\(context)")
        }

        let both: NSDragOperation = [.copy, .move, .generic]
        await check(both, [], .copy)
        await check(.move, [], [])
        await check(both, .command, .move)
        await check(.move, .command, .move)
        await check(.copy, .command, .copy)
        await check(.generic, .command, .copy)
        await check([], .command, [])
        await check(both, .option, .copy)
        await check(both, [.command, .option], .link)
        await check([], [.command, .option], [])
        // A whole volume is never a move source. Exercise the decision alone.
        let selection = [source, volume.root]
        #expect(await FileDrop.dropped(selection, into: tree.url("other"), mask: .move, modifiers: .command, copies: .live) == [])
        #expect(TestTree.listing(of: target).isEmpty)
        await volume.eject()
        #expect(tree.snapshot() == ["file", "other/", "sibling"])
    }

    /// While Command is held, macOS leaves only `.generic` of what a source offers, or nothing. Neither says that the
    /// files may be moved: only the Strata view they come from does.
    @Test func commandMovesNothingThatDoesntComeFromAStrataFileView() async throws {
        let tree = try TestTree("file", "target/")
        let source = tree.url("file"), target = tree.url("target")
        let preview = NSOutlineView()
        let cases: [(from: NSView?, offering: NSDragOperation, plain: NSDragOperation, commanded: NSDragOperation)] = [
            (nil, every, .move, .copy),
            (nil, .generic, .copy, .copy),
            (nil, [.copy, .move], .move, []),
            (DraggableAppIcon(), [.copy, .link, .generic], .copy, .copy),
            (preview, .copy, .copy, []),
            (SidebarOutlineView(), .move, [], []),
        ]
        for (from, offering, plain, commanded) in cases {
            let steps: [(NSEvent.ModifierFlags, NSDragOperation)] = [([], plain), (.command, commanded)]
            for (keys, expected) in steps {
                let drag = FileDrag([source], offering: offering, modifiers: keys)
                drag.draggingSource = from
                let decided = await FileDrop([source], into: target, info: drag, copies: .live).decided(using: DragFacts.of(drag))
                #expect(decided == expected, "\(String(describing: from)), \(offering.rawValue), \(keys.rawValue)")
            }
        }
        #expect(tree.snapshot() == ["file", "target/"])
    }

    @Test func commandNeverMovesABatchWithAnUnavailableSource() async throws {
        let tree = try TestTree("file", "locked/a", "target/")
        let parent = tree.url("locked").path
        try #require(chmod(parent, 0o555) == 0)
        defer { chmod(parent, 0o755) }
        try #require(access(parent, W_OK) != 0)
        let locked = tree.url("locked")
        #expect(await FileDrop.dropped([tree.url("file")], into: locked, mask: every, modifiers: .command, copies: .live) == [])
        #expect(await FileDrop.dropped([tree.url("file")], into: locked, mask: every, modifiers: .option, copies: .live) == [])
        for last in ["locked/a", "missing"] {
            let urls = [tree.url("file"), tree.url(last)]
            let target = tree.url("target")
            #expect(await FileDrop.dropped(urls, into: target, mask: every, modifiers: .command, copies: .live) == .copy)
            #expect(await FileDrop.dropped(urls, into: target, mask: .move, modifiers: .command, copies: .live) == [])
        }
        #expect(tree.snapshot() == ["file", "locked/", "locked/a", "target/"])
    }

    @Test func aViewMustRecognizeItsFilesAndAllowTheRequestedOperation() async throws {
        let tree = try TestTree("file", "target/")
        let env = try IndependentEnvironment()
        let copies = env.services.copies
        let source = tree.url("file"), target = tree.url("target")
        let view = FileOutlineView(copies: copies)
        let missing = FileDrag([], from: view, modifiers: .command)
        let alias = FileDrag([source], offering: every, modifiers: [.command, .option])
        alias.draggingSource = OfferingSource(.copy)
        for drag in [missing, alias] {
            let drop = FileDrop([source], into: target, info: drag, copies: copies)
            #expect(await drop.decided(using: DragFacts.of(drag)).isEmpty)
        }
        #expect(tree.snapshot() == ["file", "target/"])
    }

    @Test func movingBackThroughAFolderLinkStillDoesNothing() async throws {
        let tree = try TestTree("folder/file", "link -> folder")
        for (parent, target) in [("folder", "link"), ("link", "folder")] {
            let urls = [tree.url("\(parent)/file")]
            #expect(await FileDrop.dropped(urls, into: tree.url(target), mask: every, modifiers: .command, copies: .live) == [])
            #expect(await FileDrop.dropped(urls, into: tree.url(target), mask: every, modifiers: .option, copies: .live) == .copy)
        }
        #expect(tree.snapshot() == ["folder/", "folder/file", "link -> folder"])
    }

    @Test func theDestinationFollowsAFolderLinkButMovingTheLinkUsesItsOwnDisk() async throws {
        let volume = try await ScratchVolume.make()
        let folder = volume.url("target")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let tree = try TestTree("shortcut -> \(folder.path)", "file", "local/")
        let link = tree.url("shortcut")
        let both: NSDragOperation = [.copy, .move]
        #expect(await FileDrop.dropped([tree.url("file")], into: link, mask: both, modifiers: [], copies: .live) == .copy)
        #expect(await FileDrop.dropped([tree.url("file")], into: link, mask: both, modifiers: .command, copies: .live) == .move)
        #expect(await FileDrop.dropped([link], into: tree.url("local"), mask: both, modifiers: [], copies: .live) == .move)
        #expect(TestTree.listing(of: folder).isEmpty)
        #expect(tree.snapshot() == ["file", "local/", "shortcut -> \(folder.path)"])
        await volume.eject()
    }

    @Test func aMixedVolumeDropNeverMovesByDefaultInEitherOrder() async {
        let local = URL(filePath: "/source/file", directoryHint: .notDirectory)
        let foreign = URL(filePath: "/mounted/file", directoryHint: .notDirectory)
        let target = URL(filePath: "/destination", directoryHint: .isDirectory)
        for urls in [[local, foreign], [foreign, local]] {
            let facts = DragFacts(sequence: 10) { paths in
                Dictionary(uniqueKeysWithValues: paths.map { path in
                    (path, Self.item(path, device: path.hasPrefix("/mounted") ? 2 : 1, folder: !path.hasSuffix("/file")))
                })
            }
            let automatic = FileDrop(urls, into: target, mask: [.copy, .move], modifiers: [], copies: .live)
            let drag = FileDrag(urls, from: OfferingSource([.copy, .move]), modifiers: .command)
            let commanded = FileDrop(urls, into: target, info: drag, copies: .live)
            #expect(await automatic.decided(using: facts) == .copy)
            #expect(await commanded.decided(using: facts) == .move)
        }
    }

    /// Command and Option ask for an alias. A drop that can't be one does nothing: it never copies or moves instead.
    /// While both are held, macOS narrows what the source offers to a copy and generic, never a link (`held`).
    @Test func commandAndOptionMakeAnAliasOrNothing() async throws {
        let tree = try TestTree("a.txt", "dir/", "dir/sub/", "dir/f.txt", "locked/", "locked/x.txt", "to/", "far -> to")
        try #require(chmod(tree.url("locked").path, 0o555) == 0)
        defer { chmod(tree.url("locked").path, 0o755) }
        func dropped(_ sources: [String], _ target: String, _ mask: NSDragOperation, _ keys: NSEvent.ModifierFlags = [.command, .option]) async -> NSDragOperation {
            await FileDrop.dropped(sources.map { tree.url($0) }, into: tree.url(target), mask: mask, modifiers: keys, copies: .live)
        }
        let held: NSDragOperation = [.copy, .generic]
        for mask in [held, .generic, every] {
            #expect(await dropped(["a.txt"], "to", mask) == .link)
            #expect(await dropped(["a.txt", "dir"], "far", mask) == .link)
            // Beside the original, and out of a folder that only can't be changed itself.
            #expect(await dropped(["dir/f.txt"], "dir", mask) == .link)
            #expect(await dropped(["locked/x.txt"], "to", mask) == .link)
            #expect(await dropped(["a.txt"], "locked", mask) == [])
            #expect(await dropped(["dir"], "dir", mask) == [])
            #expect(await dropped(["a.txt", "dir"], "dir/sub", mask) == [])
        }
        for mask: NSDragOperation in [[], .copy, .move, .delete] {
            #expect(await dropped(["a.txt"], "to", mask) == [])
        }
        #expect(await dropped(["a.txt"], "to", held, [.command, .option, .shift]) == .link)
        #expect(await dropped(["a.txt"], "to", .link, .control) == [])
        #expect(tree.snapshot() == ["a.txt", "dir/", "dir/f.txt", "dir/sub/", "far -> to", "locked/", "locked/x.txt", "to/"])
    }

    @Test func noAliasGoesIntoOrComesOutOfACopy() async throws {
        let tree = try TestTree("a.txt", "to/", "Containers/c/x.txt", "Clipboard/", "Servers/")
        let server = RemoteServer(id: UUID().uuidString, kind: .sftp, name: "Server", host: "server.invalid")
        let servers = RemoteCopyStore(root: tree.url("Servers"), server: { $0 == server.id ? server : nil })
        let copies = CopyProviders([], remoteCopies: servers, containerCopies: ContainerCopyStore(root: tree.url("Containers")),
                                   clipboardRoot: tree.url("Clipboard"))
        let remote = servers.top(of: server.id)
        try FileManager.default.createDirectory(at: remote, withIntermediateDirectories: true)
        try Data("r".utf8).write(to: remote.appending(path: "r.txt"))
        try tree.add(["into -> \(remote.path)", "contained -> \(tree.url("Containers/c").path)"])
        let before = tree.snapshot()
        func dropped(_ sources: [URL], _ target: URL) async -> NSDragOperation {
            await FileDrop.dropped(sources, into: target, mask: [.copy, .generic], modifiers: [.command, .option], copies: copies)
        }
        let local = tree.url("a.txt"), to = tree.url("to"), held = remote.appending(path: "r.txt")
        #expect(await dropped([local], to) == .link)
        #expect(await FileDrop.dropped([local], into: remote, mask: every, modifiers: .option, copies: copies) == .copy)
        for target in [remote, tree.url("into"), tree.url("Containers/c"), tree.url("contained"), servers.root] {
            #expect(await dropped([local], target) == [], "\(target.lastPathComponent)")
        }
        // On one server too, where an item can otherwise be renamed.
        #expect(await dropped([held], remote) == [])
        for source in [held, tree.url("Containers/c/x.txt"), tree.url("into/r.txt"), tree.url("contained/x.txt")] {
            #expect(await dropped([local, source], to) == [], "\(source.path)")
        }
        #expect(tree.snapshot() == before)
    }

    /// A promised file doesn't exist yet, so it can't be an alias's original, and it isn't copied instead.
    @Test func promisedFilesNeverBecomeAliasesOrCopiesWithCommandAndOption() async throws {
        let tree = try TestTree("to/")
        let env = try IndependentEnvironment()
        let copies = env.services.copies, target = tree.url("to")
        for mask: NSDragOperation in [.copy, [.copy, .generic], every] {
            let drag = FileDrag(promising: ["a.txt": "promised"], offering: mask)
            drag.dragModifiers = [.command, .option]
            #expect(FileDrop.operation([], into: target, info: drag, copies: copies) == [])
            // The drag's folder was made before the keys were held.
            copies.promisedDrops.prepare(for: drag.draggingSequenceNumber)
            for _ in 0..<500 where copies.promisedDrops.readyFolder(for: drag.draggingSequenceNumber) == nil {
                try await Task.sleep(for: .milliseconds(10))
            }
            let staged = try #require(copies.promisedDrops.readyFolder(for: drag.draggingSequenceNumber))
            defer { try? FileManager.default.removeItem(at: staged) }
            drag.isButtonDown = false
            drag.dragModifiers = []
            #expect(!FileDrop.dropPromised(drag, into: target, copies: copies) { _ in Issue.record("A promised file was received") })
        }
        #expect(tree.snapshot() == ["to/"])
        withExtendedLifetime(env) {}
    }

    /// The keys go up right after the button, before a busy main thread takes the drop.
    @Test func aDropDoesWhatThePointerShowedWhenTheKeysGoUpBeforeItIsTaken() async throws {
        let tree = try TestTree("a.txt", "to/")
        let urls = [tree.url("a.txt")], target = tree.url("to")
        func shownAndDropped(_ drag: FileDrag, _ keys: NSEvent.ModifierFlags) async -> [NSDragOperation] {
            // Pressed during the drag: only what was held last counts.
            _ = FileDrop.operation(urls, into: target, info: drag, copies: .live)
            drag.dragModifiers = keys
            let shown = FileDrop.operation(urls, into: target, info: drag, copies: .live)
            drag.isButtonDown = false
            drag.dragModifiers = []
            // AppKit can ask once more before it hands over the drop.
            let asked = FileDrop.operation(urls, into: target, info: drag, copies: .live)
            let drop = FileDrop(urls, into: target, info: drag, copies: .live)
            return [shown, asked, await drop.decided(using: DragFacts(sequence: 0, read: DragFacts.read))]
        }
        #expect(await shownAndDropped(FileDrag(urls, from: OfferingSource(every)), [.command, .option]) == [.link, .link, .link])
        #expect(await shownAndDropped(FileDrag(urls, from: OfferingSource(every)), .option) == [.copy, .copy, .copy])
        // Another app's files are never moved with Command, though it offers a move again once Command is up.
        #expect(await shownAndDropped(FileDrag(urls, offering: every), .command) == [.copy, .copy, .copy])
        #expect(tree.snapshot() == ["a.txt", "to/"])
    }

    @Test func theDisplayedOfferDoesNotKeepTheSourceOrDraggingInfoAlive() throws {
        let tree = try TestTree("a", "to/")
        let env = try IndependentEnvironment()
        weak var source: FileOutlineView?
        weak var info: FileDrag?
        let drop = autoreleasepool {
            let view = FileOutlineView(copies: env.services.copies)
            let drag = FileDrag([tree.url("a")], from: view, modifiers: .command)
            source = view
            info = drag
            return FileDrop([tree.url("a")], into: tree.url("to"), info: drag, copies: env.services.copies)
        }
        #expect(info == nil && source == nil)
        withExtendedLifetime((drop, env)) {}
        #expect(tree.snapshot() == ["a", "to/"])
    }

    @Test func interleavedDragsKeepTheirOwnKeysAndRetireFinishedReads() throws {
        let tree = try TestTree("a", "b", "to/")
        let target = tree.url("to")
        let env = try IndependentEnvironment(), copies = env.services.copies
        let source = FileOutlineView(copies: copies)
        let move = FileDrag([tree.url("b")], from: source, modifiers: .command)
        weak var retired: DragFacts?
        autoreleasepool {
            let alias = FileDrag([tree.url("a")], from: source, modifiers: [.command, .option])
            retired = DragFacts.of(alias)
            #expect(FileDrop.operation([tree.url("a")], into: target, info: alias, copies: copies) == .link)
            let moving = DragFacts.of(move)
            #expect(FileDrop.operation([tree.url("b")], into: target, info: move, copies: copies) == .move)
            alias.isButtonDown = false
            alias.dragModifiers = []
            #expect(DragFacts.of(alias) === retired)
            #expect(FileDrop.operation([tree.url("a")], into: target, info: alias, copies: copies) == .link)
            #expect(DragFacts.of(move) === moving)
        }
        let next = FileDrag([tree.url("b")], from: source)
        #expect(DragFacts.of(next) !== DragFacts.of(move))
        #expect(retired == nil)
        #expect(tree.snapshot() == ["a", "b", "to/"])
    }

    @Test func aDropMovesOnTheSameDiskAndCopiesWithOption() async throws {
        let tree = try TestTree("a.txt", "to/")
        let urls = [tree.url("a.txt")]
        #expect(await FileDrop.dropped(urls, into: tree.url("to"), mask: every, modifiers: [], copies: .live) == .move)
        #expect(await FileDrop.dropped(urls, into: tree.url("to"), mask: every, modifiers: .option, copies: .live) == .copy)
        // Option pressed after macOS last narrowed the offer, which still allows a move.
        for (offered, expected) in [(every, .copy), (.move, [])] as [(NSDragOperation, NSDragOperation)] {
            let drop = FileDrop(urls, into: tree.url("to"), mask: offered, modifiers: .option, copies: .live)
            #expect(await drop.decided(using: DragFacts(sequence: 13, read: DragFacts.read)) == expected)
        }
        // What the source allows decides too: a copy when it can't be moved, nothing when neither.
        #expect(await FileDrop.dropped(urls, into: tree.url("to"), mask: .copy, modifiers: [], copies: .live) == .copy)
        #expect(await FileDrop.dropped(urls, into: tree.url("to"), mask: .move, modifiers: .option, copies: .live) == [])
        #expect(await FileDrop.dropped(urls, into: tree.url("to"), mask: .link, modifiers: [], copies: .live) == [])
        #expect(await FileDrop.dropped([], into: tree.url("to"), mask: every, modifiers: [], copies: .live) == [])
        #expect(tree.snapshot() == ["a.txt", "to/"])
    }

    @Test func nothingGoesIntoItselfOrBackWhereItIs() async throws {
        let tree = try TestTree("dir/", "dir/sub/", "dir/f.txt", "other/")
        // However the target is spelled (/var is /private/var), and when it's one of several items.
        let spelled = URL(fileURLWithPath: tree.url("dir/sub").path.replacingOccurrences(of: "/private/var/", with: "/var/"))
        for modifiers: NSEvent.ModifierFlags in [[], .option, .command] {
            #expect(await FileDrop.dropped([tree.url("dir")], into: tree.url("dir"), mask: every, modifiers: modifiers, copies: .live) == [])
            #expect(await FileDrop.dropped([tree.url("dir")], into: tree.url("dir/sub"), mask: every, modifiers: modifiers, copies: .live) == [])
            #expect(await FileDrop.dropped([tree.url("other"), tree.url("dir")], into: spelled, mask: every, modifiers: modifiers, copies: .live) == [])
        }
        // Moved back into its own folder, nothing happens; Option there makes a copy beside it, as in Finder.
        #expect(await FileDrop.dropped([tree.url("dir/f.txt")], into: tree.url("dir"), mask: every, modifiers: [], copies: .live) == [])
        #expect(await FileDrop.dropped([tree.url("dir/f.txt")], into: tree.url("dir"), mask: every, modifiers: .option, copies: .live) == .copy)
        #expect(tree.snapshot() == ["dir/", "dir/f.txt", "dir/sub/", "other/"])
    }

    @Test func aReadOnlyCopyTakesNothingAndGivesOnlyCopies() async throws {
        let tree = try TestTree("a.txt", "to/")
        // A real archive copy (on the same disk as the tree, so only being read-only makes it a copy).
        let copy = ArchiveCache.root.appending(path: "test-\(UUID().uuidString)/contents", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: copy.deletingLastPathComponent()) }
        try Data("x".utf8).write(to: copy.appending(path: "x.txt"))
        let archived = [copy.appending(path: "x.txt")]
        try tree.add(["via -> \(copy.path)"])
        let link = tree.url("via")
        for modifiers: NSEvent.ModifierFlags in [[], .command] {
            #expect(await FileDrop.dropped([tree.url("a.txt")], into: copy, mask: every, modifiers: modifiers, copies: .live) == [])
            #expect(await FileDrop.dropped(archived, into: tree.url("to"), mask: every, modifiers: modifiers, copies: .live) == .copy)
            #expect(await FileDrop.dropped(archived, into: tree.url("to"), mask: .move, modifiers: modifiers, copies: .live) == [])
            #expect(await FileDrop.dropped([tree.url("a.txt")], into: link, mask: every, modifiers: modifiers, copies: .live) == [])
            #expect(await FileDrop.dropped([tree.url("via/x.txt")], into: tree.url("to"), mask: .move, modifiers: modifiers, copies: .live) == [])
            #expect(await FileDrop.dropped([link], into: tree.url("to"), mask: .move, modifiers: modifiers, copies: .live) == .move)
        }
        // Strata's Servers folder, or a server that's gone: nothing goes there.
        #expect(await FileDrop.dropped([tree.url("a.txt")], into: RemoteCopyStore.shared.root, mask: every, modifiers: [], copies: .live) == [])
        let gone = RemoteCopyStore.shared.root.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        #expect(await FileDrop.dropped([tree.url("a.txt")], into: gone, mask: every, modifiers: [], copies: .live) == [])
        #expect(tree.snapshot() == ["a.txt", "to/", "via -> \(copy.path)"])
        #expect(TestTree.listing(of: copy) == ["x.txt"])
    }

    @Test func theSidebarsTrashTakesOnlyWhatCanBeTrashed() throws {
        let tree = try TestTree("a.txt", "disk/", "disk two/", "trash link -> \(Trash.home.path)")
        let mounts = MountPoints.current()
        try #require(mounts.contains("/"))
        #expect(SidebarViewController.canTrash([tree.url("a.txt")], copies: .live, mounts: mounts))
        // A link to the Trash is only a link.
        #expect(SidebarViewController.canTrash([tree.url("trash link")], copies: .live, mounts: mounts))
        for urls in [[], [Trash.home], [tree.url("a.txt"), Trash.home], [Trash.home.appending(path: "x.txt")],
                     [URL(fileURLWithPath: "/")], [ArchiveCache.root.appending(path: "x/contents/a.txt")]] {
            #expect(!SidebarViewController.canTrash(urls, copies: .live, mounts: mounts), "\(urls.map(\.path))")
        }
        // A disk is refused where it's mounted, however its URL is spelled, never a folder named like it beside it.
        let disk = mounts.union([tree.url("disk").path])
        #expect(!SidebarViewController.canTrash([tree.url("a.txt"), URL(fileURLWithPath: tree.url("disk").path + "/")], copies: .live, mounts: disk))
        #expect(SidebarViewController.canTrash([tree.url("disk two"), tree.url("a.txt")], copies: .live, mounts: disk))
        #expect(tree.snapshot() == ["a.txt", "disk two/", "disk/", "trash link -> \(Trash.home.path)"])
    }

    /// A disk reached through a link in its path isn't in the mount table by that spelling: Move to Trash, from
    /// anywhere, asks the item itself and leaves it alone. (Only the decision is tested: a disk is never handed to the
    /// Trash in a test.)
    @Test func trashingRefusesADiskHoweverItsReached() async throws {
        let tree = try TestTree("a.txt", "volumes -> /System/Volumes")
        let data = tree.url("volumes/Data")
        #expect(SidebarViewController.canTrash([data], copies: .live, mounts: MountPoints.current()))
        #expect(FileOps.isWholeDisk(data) && FileOps.isWholeDisk(URL(fileURLWithPath: "/")))
        #expect(!FileOps.isWholeDisk(tree.url("a.txt")) && !FileOps.isWholeDisk(tree.url("volumes")))
        // A selection holding one is refused as a whole, before anything moves; without one, each item goes once.
        #expect(FileOps.trashable([tree.url("a.txt"), data], copies: .live) == nil)
        #expect(FileOps.trashable([tree.url("a.txt"), tree.url("a.txt"), Trash.home], copies: .live) == [tree.url("a.txt")])
        // Ask Strata's plans: one holding a disk among its Trash steps is refused before any step runs.
        #expect(await PlanTransaction.firstDisk(in: [tree.url("a.txt"), data]) == data)
        #expect(await PlanTransaction.firstDisk(in: [tree.url("a.txt")]) == nil)
        #expect(tree.snapshot() == ["a.txt", "volumes -> /System/Volumes"])
    }

    /// A disk check asks again each time, never answering from what a URL was told before: the same URL, once a link on
    /// its way leads to a disk, is refused.
    @Test func aDiskCheckAsksAgainEachTime() throws {
        let tree = try TestTree("plain/", "plain/Data/", "via -> plain")
        let item = tree.url("via/Data")
        #expect(!FileOps.isWholeDisk(item))
        try FileManager.default.removeItem(at: tree.url("via"))
        try FileManager.default.createSymbolicLink(atPath: tree.url("via").path, withDestinationPath: "/System/Volumes")
        #expect(FileOps.isWholeDisk(item))
        #expect(FileOps.trashable([item], copies: .live) == nil)
        #expect(tree.snapshot() == ["plain/", "plain/Data/", "via -> /System/Volumes"])
    }

    nonisolated private static func item(_ path: String, device: dev_t = 1, folder: Bool = true, package: Bool = false) -> DragFacts.Fact {
        let identity = FileIdentity(device: device, inode: 1, birthSeconds: 0, birthNanoseconds: 0)
        return DragFacts.Fact(realPath: path, identity: identity, opens: folder, isPackage: package,
                       isFolder: folder, isVolume: false, canChangeContents: folder)
    }

    /// While a drag moves, its checks go by what the paths say until the disk's answers arrive, read away from the main
    /// thread once per drag for every path asked about, a batch per disk; then they go by those, and ask nothing more.
    @Test func aDragsChecksAreReadOnceAwayFromTheMainThread() async {
        let asked = OSAllocatedUnfairLock(initialState: [[String]]())
        let facts = DragFacts(sequence: 7) { paths in
            asked.withLock { $0.append(paths.sorted()) }
            // The link leads into the dragged folder, and the share is on the same disk as the home folder.
            return Dictionary(uniqueKeysWithValues: paths.map { path in
                (path, Self.item(path == "/Volumes/Share/link" ? "/Volumes/Share/a" : path))
            })
        }
        let dragged = [URL(fileURLWithPath: "/Volumes/Share/a")]
        let link = URL(fileURLWithPath: "/Volumes/Share/link"), home = URL(fileURLWithPath: "/Users/someone")
        let drop = FileDrop(dragged, into: home, mask: [.copy, .move], modifiers: [], copies: .live)
        #expect(facts.destination(link, for: dragged) == .other)
        #expect(drop.operation(using: facts) == .copy)
        #expect(!facts.opens(link))
        await facts.settled()
        let batches: Set = [["/Users/someone"], ["/Volumes/Share", "/Volumes/Share/a", "/Volumes/Share/link"]]
        #expect(Set(asked.withLock { $0 }) == batches)
        #expect(facts.destination(link, for: dragged) == .insideSelection)
        #expect(drop.operation(using: facts) == .move)
        #expect(facts.opens(link))
        await facts.settled()
        #expect(asked.withLock { $0.count } == 2)
    }

    /// A drop is decided from what the disk says of every path it asks about, never from what the paths say: two
    /// folders spelled on one share can be on different disks, and a copy taken for a move would remove the originals.
    @Test func aDropGoesByWhatTheDiskSaysNeverByThePaths() async {
        let facts = DragFacts(sequence: 8) { paths in
            Dictionary(uniqueKeysWithValues: paths.map { path in
                (path, Self.item(path, device: path.hasPrefix("/Volumes/Share/b") ? 2 : 1))
            })
        }
        let dragged = [URL(fileURLWithPath: "/Volumes/Share/a/x.txt")], target = URL(fileURLWithPath: "/Volumes/Share/b")
        let drop = FileDrop(dragged, into: target, mask: [.copy, .move], modifiers: [], copies: .live)
        #expect(drop.operation(using: facts) == .move)
        #expect(await drop.decided(using: facts) == .copy)
    }

    /// A share that doesn't answer holds up only the drops that ask it something: one between folders elsewhere is
    /// decided at once, and the share's own once it answers.
    @Test func aDiskThatDoesntAnswerHoldsUpOnlyItsOwnDrops() async {
        let answer = DispatchSemaphore(value: 0), answeredFirst = OSAllocatedUnfairLock(initialState: false)
        let facts = DragFacts(sequence: 9) { paths in
            if paths.contains(where: { $0.hasPrefix("/Volumes/Stuck") }) { answer.wait() }
            return Dictionary(uniqueKeysWithValues: paths.map { ($0, Self.item($0)) })
        }
        let share = FileDrop([URL(fileURLWithPath: "/Volumes/Stuck/a/x.txt")], into: URL(fileURLWithPath: "/Volumes/Stuck/b"),
                             mask: [.copy, .move], modifiers: [], copies: .live)
        let stuck = Task { await share.decided(using: facts) }
        // A drop that waited for the share would wait for ever: the share answers after a while anyway, so that fails
        // rather than hangs.
        let fallback = Task {
            try await Task.sleep(for: .seconds(120))
            answeredFirst.withLock { $0 = true }
            answer.signal()
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let local = FileDrop([home.appending(path: "a.txt")], into: home.appending(path: "b", directoryHint: .isDirectory),
                             mask: [.copy, .move], modifiers: [], copies: .live)
        #expect(await local.decided(using: facts) == .move)
        #expect(!answeredFirst.withLock { $0 })
        fallback.cancel()
        answer.signal()
        #expect(await stuck.value == .move)
    }

    /// Folders dragged into Favorites are known for folders by what the drag's facts read (never a package or a file),
    /// and nothing is taken for one before that.
    @Test func aDraggedFolderIsKnownForOneOnceRead() async {
        let facts = DragFacts(sequence: 10) { paths in
            Dictionary(uniqueKeysWithValues: paths.map { path in
                (path, Self.item(path, folder: !path.hasSuffix(".txt"), package: path.hasSuffix(".app")))
            })
        }
        let urls = ["/Users/someone/Folder", "/Applications/Some.app", "/Users/someone/a.txt"].map { URL(fileURLWithPath: $0) }
        #expect(urls.map(facts.isPlainFolder) == [false, false, false])
        await facts.settled()
        #expect(urls.map(facts.isPlainFolder) == [true, false, false])
    }
}
