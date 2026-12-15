import AppKit
import Foundation
import Testing
@testable import Strata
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
        let folder = try await prepared(drag, in: tree.url("staging"))
        let files = await received(drag, into: folder)
        #expect(files.map(\.lastPathComponent) == ["a.txt", "ab.txt"])
        #expect(try files.map { try String(contentsOf: $0, encoding: .utf8) } == ["first", "second"])
        #expect(Set(files.map { $0.deletingLastPathComponent() }) == [folder])
        #expect(UUID(uuidString: folder.lastPathComponent) != nil && folder.deletingLastPathComponent().path == tree.url("staging").path)
        #expect(tree.snapshot() == ["staging/", "staging/\(folder.lastPathComponent)/", "staging/\(folder.lastPathComponent)/a.txt",
                                    "staging/\(folder.lastPathComponent)/ab.txt", "staging/keep.txt", "to/"])
    }

    @Test func aDropWaitsForItsFolderAndNeverUsesAnotherDragsFolder() async throws {
        let tree = try TestTree("to/", "staging/")
        let first = FileDrag(promising: ["a.txt": "a"]), second = FileDrag(promising: ["b.txt": "b"])
        defer { for drag in [first, second] { drag.draggingPasteboard.releaseGlobally() } }
        #expect(PromiseStaging.readyFolder(for: first.draggingSequenceNumber) == nil)
        #expect(!FileDrop.dropPromised(first, into: tree.url("to"), copies: .live) { _ in })
        // Dropped the moment the drag arrives, before its folder has been made: refused, nothing received.
        PromiseStaging.prepare(for: first.draggingSequenceNumber, in: tree.url("staging"))
        #expect(PromiseStaging.readyFolder(for: first.draggingSequenceNumber) == nil)
        #expect(!FileDrop.dropPromised(first, into: tree.url("to"), copies: .live) { _ in })
        let firstFolder = try await prepared(first, in: tree.url("staging"))
        let secondFolder = try await prepared(second, in: tree.url("staging"))
        #expect(firstFolder != secondFolder)
        #expect(PromiseStaging.readyFolder(for: first.draggingSequenceNumber) == firstFolder)
        #expect(tree.snapshot().filter { $0.hasPrefix("to") } == ["to/"])
    }

    @Test func aFileTheSourceFailsToWriteDoesntStopTheOthers() async throws {
        let tree = try TestTree("staging/")
        let drag = FileDrag(promising: ["bad.txt": "x", "good.txt": "fine"], failing: ["bad.txt"])
        defer { drag.draggingPasteboard.releaseGlobally() }
        let folder = try await prepared(drag, in: tree.url("staging"))
        let files = await received(drag, into: folder)
        #expect(files.map(\.lastPathComponent) == ["good.txt"])
        #expect(try String(contentsOf: files[0], encoding: .utf8) == "fine")
    }

    @Test func aFileThatLandedOutsideTheDragsFolderIsNeverTaken() async throws {
        let tree = try TestTree("staging/")
        let drag = FileDrag(promising: ["../outside.txt": "x", "inside.txt": "fine"])
        defer { drag.draggingPasteboard.releaseGlobally() }
        let folder = try await prepared(drag, in: tree.url("staging"))
        let files = await received(drag, into: folder)
        #expect(files.map(\.lastPathComponent) == ["inside.txt"])
    }

    @Test func aSweepRemovesOnlyOldDropFoldersOfItsOwn() throws {
        let old = UUID().uuidString, fresh = UUID().uuidString, file = UUID().uuidString, target = UUID().uuidString
        let tree = try TestTree("root/", "root/\(old)/", "root/\(old)/a.txt", "root/\(fresh)/", "root/\(fresh)/b.txt",
                                "root/\(old.lowercased()) copy/", "root/\(old.lowercased()) copy/c.txt",
                                "root/\(file)", "keep/", "keep/precious.txt", "root/\(target) -> keep")
        let now = Date()
        for name in [old, "\(old.lowercased()) copy"] {
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-3 * 86_400)], ofItemAtPath: tree.url("root/\(name)").path)
        }
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-3 * 86_400)], ofItemAtPath: tree.url("root/\(file)").path)
        // A link is a link, however old what it points at is (its dates are that item's).
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-3 * 86_400)], ofItemAtPath: tree.url("root/\(target)").path)
        PromiseStaging.sweep(tree.url("root"), olderThan: 86_400, now: now)
        let kept = ["keep/", "keep/precious.txt", "root/", "root/\(old.lowercased()) copy/", "root/\(old.lowercased()) copy/c.txt",
                    "root/\(file)", "root/\(fresh)/", "root/\(fresh)/b.txt", "root/\(target) -> keep"]
        #expect(tree.snapshot().sorted() == kept.sorted())
    }

    private func prepared(_ drag: FileDrag, in root: URL) async throws -> URL {
        PromiseStaging.prepare(for: drag.draggingSequenceNumber, in: root)
        for _ in 0..<500 where PromiseStaging.readyFolder(for: drag.draggingSequenceNumber) == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        return try #require(PromiseStaging.readyFolder(for: drag.draggingSequenceNumber))
    }

    private func received(_ drag: FileDrag, into folder: URL) async -> [URL] {
        await withCheckedContinuation { continuation in
            PromiseStaging.receive(drag.promised, into: folder) { continuation.resume(returning: $0) }
        }
    }
}
