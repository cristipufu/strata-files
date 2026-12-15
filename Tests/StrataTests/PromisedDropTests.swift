import AppKit
import Foundation
import Testing
@testable import Strata
@testable import StrataConnections
@testable import StrataFiles

/// Files another app promises to write (BetterZip's archive contents, Mail's attachments): received into a folder of
/// Strata's own, then copied like any dragged files. They're copied and never moved, never into what can't change, and
/// a drag that names its files is dropped as those files.
struct PromisedDropTests {
    private let every = NSDragOperation.every

    @Test func promisedFilesAreCopiedAndNeverMovedOrLinked() throws {
        let tree = try TestTree("to/")
        for mask in [NSDragOperation.copy, .generic, every] {
            #expect(FileDrop.promisedOperation(into: tree.url("to"), mask: mask, copies: .live) == .copy)
        }
        for mask in [NSDragOperation.move, .link, .delete, []] {
            #expect(FileDrop.promisedOperation(into: tree.url("to"), mask: mask, copies: .live) == [])
        }
        #expect(tree.snapshot() == ["to/"])
    }

    @Test func promisedFilesGoNowhereAFolderCantTakeThem() throws {
        let tree = try TestTree("to/")
        let copy = ArchiveCache.root.appending(path: "test-\(UUID().uuidString)/contents", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: copy, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: copy.deletingLastPathComponent()) }
        #expect(FileDrop.promisedOperation(into: copy, mask: every, copies: .live) == [])
        // Strata's Servers folder, or a server that's gone.
        #expect(FileDrop.promisedOperation(into: RemoteCopyStore.shared.root, mask: every, copies: .live) == [])
        let gone = RemoteCopyStore.shared.root.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        #expect(FileDrop.promisedOperation(into: gone, mask: every, copies: .live) == [])
        #expect(tree.snapshot() == ["to/"])
    }

    @Test func anOpenTrashAndABucketListRefusePromisesBeforeRequestingFiles() throws {
        let tree = try TestTree()
        let server = RemoteServer(id: UUID().uuidString, kind: .s3, name: "Buckets", host: "storage.example",
                                  bucket: "", region: "auto", accessKeyID: "test12345")
        let servers = RemoteCopyStore(root: tree.url("servers"), server: { $0 == server.id ? server : nil })
        let copies = CopyProviders([], remoteCopies: servers, containerCopies: ContainerCopyStore(root: tree.url("containers")),
                                   clipboardRoot: tree.url("clipboard"))
        let account = servers.top(of: server.id)
        #expect(FileDrop.promisedOperation(into: Trash.home, mask: every, copies: copies) == [])
        #expect(FileDrop.promisedOperation(into: account, mask: every, copies: copies) == [])
        #expect(FileDrop.promisedOperation(into: account.appending(path: "bucket"), mask: every, copies: copies) == .copy)
        #expect(tree.snapshot().isEmpty)
    }

    @Test func aReceiverCanReportSeveralFilesAfterTheDropStarts() async throws {
        let tree = try TestTree("staging/a", "staging/b", "staging/c")
        let batch = PromisedBatch(names: ["b", "missing", "a"])
        let final = PromisedBatch(names: ["c"])
        #expect(batch.fileNames.isEmpty && final.fileNames.isEmpty)
        let files = try await received([batch, final], into: tree.url("staging/"))
        #expect(files.map(\.lastPathComponent) == ["a", "b", "c"])
    }

    @Test func aDragIsPromisedOnlyWhenItNamesNoFiles() throws {
        let tree = try TestTree("a.txt", "to/")
        let promised = FileDrag(promising: ["p.txt": "p"])
        let files = FileDrag(tree.url("a.txt"))
        let both = FileDrag(promising: ["p.txt": "p"])
        both.draggingPasteboard.writeObjects([tree.url("a.txt")] as [NSURL])
        defer { for drag in [promised, files, both] { drag.draggingPasteboard.releaseGlobally() } }
        #expect(FileDrop.promises(promised, copies: .live) && FileDrop.urls(promised, copies: .live).isEmpty)
        #expect(!FileDrop.promises(files, copies: .live))
        #expect(!FileDrop.promises(FileDrag([]), copies: .live))
        // Dropped as the files it names: nothing is received for it.
        #expect(!FileDrop.promises(both, copies: .live) && FileDrop.urls(both, copies: .live) == [tree.url("a.txt")])
        #expect(!FileDrop.dropPromised(both, into: tree.url("to"), copies: .live) { _ in })
        #expect(FileDrop.operation([], into: tree.url("to"), info: promised, copies: .live) == .copy)
        #expect(FileDrop.operation([], into: tree.url("to"), info: FileDrag([]), copies: .live) == [])
        #expect(tree.snapshot() == ["a.txt", "to/"])
    }

    @Test func aPromisedDropIsRefusedWhereItWouldChangeNothing() throws {
        let tree = try TestTree("to/")
        let moving = FileDrag(promising: ["p.txt": "p"], offering: .move)
        defer { moving.draggingPasteboard.releaseGlobally() }
        #expect(!FileDrop.dropPromised(moving, into: tree.url("to"), copies: .live) { _ in })
        #expect(FileDrop.operation([], into: tree.url("to"), info: moving, copies: .live) == [])
        #expect(tree.snapshot() == ["to/"])
    }

    @Test func receivedFilesLandInTheDragsOwnFolderNotWhereTheyAreDropped() async throws {
        let tree = try TestTree("to/", "staging/", "staging/keep.txt")
        let drag = FileDrag(promising: ["a.txt": "first", "ab.txt": "second"])
        defer { drag.draggingPasteboard.releaseGlobally() }
        let folder = try await prepared(drag, in: PromisedDropFolders(root: tree.url("staging")))
        let files = try await received(drag.promised, into: folder)
        #expect(files.map(\.lastPathComponent) == ["a.txt", "ab.txt"])
        #expect(try files.map { try String(contentsOf: $0, encoding: .utf8) } == ["first", "second"])
        #expect(Set(files.map { $0.deletingLastPathComponent() }) == [folder])
        #expect(UUID(uuidString: folder.lastPathComponent) != nil && folder.deletingLastPathComponent().path == tree.url("staging").path)
        #expect(tree.snapshot() == ["staging/", "staging/\(folder.lastPathComponent)/", "staging/\(folder.lastPathComponent)/a.txt",
                                    "staging/\(folder.lastPathComponent)/ab.txt", "staging/keep.txt", "to/"])
    }

    @Test func aDropWaitsForItsFolderAndNeverUsesAnotherDragsFolder() async throws {
        let tree = try TestTree("to/", "staging/")
        let env = try IndependentEnvironment()
        let copies = env.services.copies
        let folders = copies.promisedDrops
        let first = FileDrag(promising: ["a.txt": "a"]), second = FileDrag(promising: ["b.txt": "b"])
        defer { for drag in [first, second] { drag.draggingPasteboard.releaseGlobally() } }
        #expect(folders.readyFolder(for: first.draggingSequenceNumber) == nil)
        #expect(!FileDrop.dropPromised(first, into: tree.url("to"), copies: copies) { _ in })
        // Dropped the moment the drag arrives, before its folder has been made: refused, nothing received.
        folders.prepare(for: first.draggingSequenceNumber)
        #expect(folders.readyFolder(for: first.draggingSequenceNumber) == nil)
        #expect(!FileDrop.dropPromised(first, into: tree.url("to"), copies: copies) { _ in })
        let firstFolder = try await prepared(first, in: folders)
        let secondFolder = try await prepared(second, in: folders)
        #expect(firstFolder != secondFolder)
        #expect(folders.readyFolder(for: first.draggingSequenceNumber) == firstFolder)
        #expect(folders.takeFolder(for: first.draggingSequenceNumber) == firstFolder)
        #expect(folders.takeFolder(for: first.draggingSequenceNumber) == nil)
        #expect(folders.readyFolder(for: second.draggingSequenceNumber) == secondFolder)
        withExtendedLifetime(env) {}
        #expect(tree.snapshot().filter { $0.hasPrefix("to") } == ["to/"])
    }

    @Test func aFileTheSourceFailsToWriteDoesntStopTheOthers() async throws {
        let tree = try TestTree("staging/")
        let drag = FileDrag(promising: ["bad.txt": "x", "good.txt": "fine"], failing: ["bad.txt"])
        defer { drag.draggingPasteboard.releaseGlobally() }
        let folder = try await prepared(drag, in: PromisedDropFolders(root: tree.url("staging")))
        let files = try await received(drag.promised, into: folder)
        try #require(files.map(\.lastPathComponent) == ["good.txt"])
        #expect(try String(contentsOf: files[0], encoding: .utf8) == "fine")
    }

    @Test func aFileThatLandedOutsideTheDragsFolderIsNeverTaken() async throws {
        let tree = try TestTree("staging/")
        let drag = FileDrag(promising: ["../outside.txt": "x", "inside.txt": "fine"])
        defer { drag.draggingPasteboard.releaseGlobally() }
        let folder = try await prepared(drag, in: PromisedDropFolders(root: tree.url("staging")))
        let files = try await received(drag.promised, into: folder)
        #expect(files.map(\.lastPathComponent) == ["inside.txt"])
    }

    @Test func aSweepRemovesOnlyOldDropFoldersOfItsOwn() throws {
        let old = UUID().uuidString, fresh = UUID().uuidString, file = UUID().uuidString, target = UUID().uuidString
        let tree = try TestTree("root/", "root/\(old)/", "root/\(old)/a.txt", "root/\(fresh)/", "root/\(fresh)/b.txt",
                                "root/\(old.lowercased()) copy/", "root/\(old.lowercased()) copy/c.txt",
                                "root/\(file)", "keep/", "keep/precious.txt", "root/\(target) -> keep")
        // Age the link itself as well as its target, without writing through it.
        let now = Date().addingTimeInterval(3 * 86_400)
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: tree.url("root/\(fresh)").path)
        let sweep = try #require(PromisedDropFolders(root: tree.url("root")).beginSweep())
        sweep.removeExpired(keeping: [], now: now)
        let kept = ["keep/", "keep/precious.txt", "root/", "root/\(old.lowercased()) copy/", "root/\(old.lowercased()) copy/c.txt",
                    "root/\(file)", "root/\(fresh)/", "root/\(fresh)/b.txt", "root/\(target) -> keep"]
        #expect(tree.snapshot().sorted() == kept.sorted())
    }

    @Test func aLaterDragAndAnotherInstanceLeaveAnActiveSourceAvailableForRetry() async throws {
        let tree = try TestTree("neighbor")
        let root = tree.url("drops")
        let other = PromisedDropFolders(root: root)
        let first = FileDrag(promising: ["paused.txt": "original"])
        let next = FileDrag(promising: ["new.txt": "new"])
        defer { for drag in [first, next] { drag.draggingPasteboard.releaseGlobally() } }
        let source: URL
        do {
            let active = PromisedDropFolders(root: root)
            let folder = try await prepared(first, in: active)
            let files = try await received(first.promised, into: folder)
            source = try #require(files.first)
            try FileManager.default.setAttributes([.modificationDate: Date.distantPast], ofItemAtPath: folder.path)
            _ = try await prepared(next, in: active)
            #expect(active.beginSweep() == nil)
            #expect(other.beginSweep() == nil)
            #expect(try String(contentsOf: source, encoding: .utf8) == "original")
            withExtendedLifetime(active) {}
        }
        let sweep = try #require(other.beginSweep())
        sweep.removeExpired(keeping: [])
        #expect(!FileManager.default.fileExists(atPath: source.path))
        #expect(tree.text("neighbor") == "neighbor")
    }

    @Test func aRedirectedStagingRootReceivesAndRemovesNothing() async throws {
        let name = UUID().uuidString
        let tree = try TestTree("other/\(name)/keep", "drops -> other")
        let folders = PromisedDropFolders(root: tree.url("drops"))
        let before = tree.snapshot()
        await folders.prepare(for: 17).value
        #expect(folders.readyFolder(for: 17) == nil)
        #expect(folders.beginSweep() == nil)
        #expect(tree.snapshot() == before)
        #expect(tree.text("other/\(name)/keep") == "other/\(name)/keep")
    }

    private func prepared(_ drag: FileDrag, in folders: PromisedDropFolders) async throws -> URL {
        await folders.prepare(for: drag.draggingSequenceNumber).value
        return try #require(folders.readyFolder(for: drag.draggingSequenceNumber))
    }

    private func received(_ receivers: [any PromisedFileReceiving], into folder: URL) async throws -> [URL] {
        var delivered: [URL]?
        PromiseStaging.receive(receivers, into: folder) { urls in
            #expect(delivered == nil)
            delivered = urls
        }
        for _ in 0..<500 where delivered == nil { try await Task.sleep(for: .milliseconds(20)) }
        return try #require(delivered)
    }
}

/// AppKit exposes a receiver's names only after it has been asked for its files.
private final class PromisedBatch: PromisedFileReceiving {
    let names: [String]
    private(set) var fileNames: [String] = []

    init(names: [String]) { self.names = names }

    func receivePromisedFiles(atDestination folder: URL, options: [AnyHashable: Any], operationQueue: OperationQueue,
                              reader: @escaping (URL, (any Error)?) -> Void) {
        fileNames = names
        for name in names {
            reader(folder.appending(path: name), name == "missing" ? CocoaError(.fileWriteUnknown) : nil)
        }
    }
}
