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
        let request = FileDrop([source], into: target, mask: .move, modifiers: .command, copies: .live)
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
                #expect(drop.mode == .move && drop.sources == [source] && drop.target == target)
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
        let request = FileDrop([source], into: target, mask: every, modifiers: .command, copies: .live)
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
            let drag = FileDrag([source], offering: mask, modifiers: modifiers)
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
        await check(both, [.command, .option], .copy)
        await check(.link, [.command, .option], [])
        // A whole volume is never a move source. Exercise the decision alone.
        let selection = [source, volume.root]
        #expect(await FileDrop.dropped(selection, into: tree.url("other"), mask: .move, modifiers: .command, copies: .live) == [])
        #expect(TestTree.listing(of: target).isEmpty)
        await volume.eject()
        #expect(tree.snapshot() == ["file", "other/", "sibling"])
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
            let commanded = FileDrop(urls, into: target, mask: [.copy, .move], modifiers: .command, copies: .live)
            #expect(await automatic.decided(using: facts) == .copy)
            #expect(await commanded.decided(using: facts) == .move)
        }
    }

    @Test func aDropMovesOnTheSameDiskAndCopiesWithOption() async throws {
        let tree = try TestTree("a.txt", "to/")
        let urls = [tree.url("a.txt")]
        #expect(await FileDrop.dropped(urls, into: tree.url("to"), mask: every, modifiers: [], copies: .live) == .move)
        #expect(await FileDrop.dropped(urls, into: tree.url("to"), mask: every, modifiers: .option, copies: .live) == .copy)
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
        DragFacts.Fact(realPath: path, device: device, opens: folder, isPackage: package,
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
