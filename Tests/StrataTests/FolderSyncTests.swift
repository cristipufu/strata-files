import Foundation
import Testing
@testable import Strata
@testable import StrataAI
@testable import StrataConnections
@testable import StrataDev
@testable import StrataFiles
@testable import StrataQueue
@testable import StrataModel
@testable import StrataSearch

/// Compare Folders and Sync: only a one-way sync with "Move extras to the Trash" ever trashes anything, only on the side
/// being synced to, and only items the other side doesn't have; what couldn't be read is never touched.
struct FolderSyncTests {
    private func compare(_ tree: TestTree) async -> FolderCompare.Result {
        await FolderCompare.compare(tree.url("left"), tree.url("right"), contents: false, includeHidden: false,
                                    control: FolderCompare.Control()) { _ in }
    }

    private func actions(_ result: FolderCompare.Result, _ direction: FolderCompare.Direction, mirror: Bool)
        -> [(FolderCompare.Difference, FolderCompare.Action)] {
        result.differences.map { ($0, FolderCompare.defaultAction(for: $0.kind, direction: direction, mirror: mirror)) }
    }

    /// A folder and one inside it are never compared for a sync, however a link spells them apart: it would copy a
    /// folder into itself, or trash one side's own folder.
    @Test func aFolderAndOneInsideItAreNeverComparedForASync() async throws {
        let tree = try TestTree("left/", "left/inner/", "left/inner/a.txt", "link -> left")
        for (a, b) in [("link", "left/inner"), ("left/inner", "link"), ("left", "link")] {
            let result = await FolderCompare.compare(tree.url(a), tree.url(b), contents: false, includeHidden: false,
                                                     control: FolderCompare.Control()) { _ in }
            #expect(result.failure == String(localized: "A folder can’t be copied into itself"), "\(a), \(b)")
            #expect(result.differences.isEmpty, "\(a), \(b)")
        }
        #expect(tree.snapshot() == ["left/", "left/inner/", "left/inner/a.txt", "link -> left"])
    }

    @Test func onlyAMirrorTrashesAndOnlyOnTheSideSyncedTo() {
        let kinds: [FolderCompare.Kind] = [.onlyLeft, .onlyRight, .leftNewer, .rightNewer, .changed, .kindsDiffer, .unknown]
        for direction in FolderCompare.Direction.allCases {
            for mirror in [false, true] {
                for kind in kinds {
                    let action = FolderCompare.defaultAction(for: kind, direction: direction, mirror: mirror)
                    let trashes = action == .trashLeft || action == .trashRight
                    #expect(!trashes || mirror, "\(direction) \(kind)")
                    #expect(action != .trashRight || (direction == .leftToRight && kind == .onlyRight), "\(direction) \(kind)")
                    #expect(action != .trashLeft || (direction == .rightToLeft && kind == .onlyLeft), "\(direction) \(kind)")
                    #expect(kind != .unknown || action == .skip)
                    #expect(FolderCompare.actions(for: kind).contains(action), "\(direction) \(kind)")
                }
            }
        }
    }

    @Test func aMirrorTrashesOnlyWhatTheSourceLacks() async throws {
        let tree = try TestTree("left/", "left/same.txt", "left/sub/", "left/sub/a.txt", "left/only left.txt",
                                "right/", "right/same.txt", "right/sub/", "right/sub/a.txt", "right/sub/extra.txt",
                                "right/extra folder/", "right/extra folder/inner.txt", "right/extra.txt")
        let result = await compare(tree)
        #expect(result.isComplete)
        let trashed = actions(result, .leftToRight, mirror: true).filter { $0.1 == .trashRight }.map(\.0.rightPath)
        #expect(Set(trashed) == ["sub/extra.txt", "extra folder", "extra.txt"])
        for path in trashed { #expect(!FileManager.default.fileExists(atPath: tree.url("left").appending(path: path).path)) }
        // The other way round, the right is the source: nothing on it is ever trashed.
        #expect(!actions(result, .rightToLeft, mirror: true).contains { $0.1 == .trashRight })
        #expect(actions(result, .rightToLeft, mirror: true).filter { $0.1 == .trashLeft }.map(\.0.leftPath) == ["only left.txt"])
        // Both ways, nothing is trashed at all.
        #expect(!actions(result, .bothWays, mirror: true).contains { $0.1 == .trashLeft || $0.1 == .trashRight })
    }

    @Test func aFolderThatCantBeReadIsLeftAlone() async throws {
        let tree = try TestTree("left/", "left/a.txt", "right/", "right/a.txt", "right/private/", "right/private/secret.txt")
        chmod(tree.url("right/private").path, 0)
        defer { chmod(tree.url("right/private").path, 0o755) }
        let result = await compare(tree)
        let mirrored = actions(result, .leftToRight, mirror: true)
        #expect(!mirrored.contains { $0.1 == .trashRight })
        #expect(mirrored.contains { $0.0.rightPath.hasPrefix("private") && $0.0.kind == .unknown })
    }

    /// An item whose details can't be read is still there: its copy on the other side is no extra.
    @Test func anItemThatCantBeReadIsLeftAlone() async throws {
        let tree = try TestTree("left/", "left/a.txt", "right/", "right/a.txt")
        let denied = try #require(acl_from_text("!#acl 1\ngroup:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:everyone:12:deny:readattr\n"))
        defer { acl_free(UnsafeMutableRawPointer(denied)) }
        try #require(acl_set_file(tree.url("left/a.txt").path, ACL_TYPE_EXTENDED, denied) == 0)
        let result = await compare(tree)
        #expect(result.differences.map(\.rightPath) == ["a.txt"])
        #expect(result.differences.map(\.kind) == [.unknown])
        #expect(actions(result, .leftToRight, mirror: true).map(\.1) == [.skip])
    }

    /// A folder that can be read but not entered looks empty: the other side isn't all extras.
    @Test(arguments: ["left", "right"]) func aSideThatCantBeReadIsNeverSynced(_ side: String) async throws {
        let tree = try TestTree("left/", "left/a.txt", "right/", "right/a.txt")
        chmod(tree.url(side).path, 0o400)
        defer { chmod(tree.url(side).path, 0o755) }
        let result = await compare(tree)
        #expect(result.failure == String(localized: "“\(side)” can’t be read."))
        #expect(!result.isComplete)
        #expect(result.differences.isEmpty)
    }

    /// A side can go away while it's read, as when its disk is disconnected: what wasn't reached by then isn't missing.
    @Test func aSideThatGoesAwayWhileItsReadIsNeverSynced() async throws {
        let tree = try TestTree("left/photos/", "right/photos/")
        for number in 0..<2100 {
            try Data().write(to: tree.url("left/photos/\(number).jpg"))
            try Data().write(to: tree.url("right/photos/\(number).jpg"))
        }
        let left = tree.url("left"), elsewhere = tree.url("elsewhere")
        let result = await FolderCompare.compare(left, tree.url("right"), contents: false, includeHidden: false,
                                                 control: FolderCompare.Control()) { read in
            // The first progress there is, with a hundred photos still to go. An empty folder stays where a disk was.
            if read == 2000 { #expect(rename(left.path, elsewhere.path) == 0 && mkdir(left.path, 0o755) == 0) }
        }
        #expect(result.failure == String(localized: "“left” can’t be read."))
        #expect(!result.isComplete)
        #expect(result.differences.isEmpty)
        #expect(TestTree.listing(of: tree.url("elsewhere/photos")) == TestTree.listing(of: tree.url("right/photos")))
    }

    @Test func namesThatDifferOnlyInCaseAreTheSameItem() async throws {
        let tree = try TestTree("left/", "left/report.txt", "right/", "right/Report.txt")
        let result = await compare(tree)
        #expect(!actions(result, .leftToRight, mirror: true).contains { $0.1 == .trashRight })
    }

    // MARK: - Carrying out a sync

    @Test func aPlanTrashesOnlyOnItsOwnSideAndSkipsWhatsNotAllowed() {
        let left = URL(fileURLWithPath: "/L"), right = URL(fileURLWithPath: "/R")
        func item(_ path: String) -> FolderCompare.Item { FolderCompare.Item(isDirectory: false, isLink: false, size: 1, modified: .now, path: path) }
        let differences = [
            FolderCompare.Difference(id: "extra.txt", kind: .onlyRight, left: nil, right: item("extra.txt")),
            FolderCompare.Difference(id: "report.txt", kind: .leftNewer, left: item("report.txt"), right: item("Report.txt")),
            FolderCompare.Difference(id: "both.txt", kind: .changed, left: item("both.txt"), right: item("both.txt")),
        ]
        // "Trash on the right" for an item both sides have isn't something a sync can do: it's skipped.
        let plan = FolderCompare.syncPlan(differences, actions: ["extra.txt": .trashRight, "report.txt": .copyRight,
                                                                 "both.txt": .trashRight], left: left, right: right)
        #expect(plan.trashRight.map(\.path) == ["/R/extra.txt"])
        #expect(plan.trashLeft.isEmpty && plan.toLeft.isEmpty)
        // A copy replaces the item as the right side spells it.
        #expect(plan.toRight == [TransferMove(from: URL(fileURLWithPath: "/L/report.txt"), to: URL(fileURLWithPath: "/R/Report.txt"))])
    }

    @Test func aMirrorMakesTheOtherSideMatchAndTrashesOnlyItsExtras() async throws {
        let tree = try TestTree("left/", "left/a.txt", "left/sub/", "left/sub/b.txt", "left/new.txt",
                                "right/", "right/a.txt", "right/sub/", "right/sub/b.txt", "right/sub/extra.txt", "right/old/",
                                "right/old/inner.txt", "elsewhere.txt")
        defer { tree.removeFromTrash() }
        try Data("changed".utf8).write(to: tree.url("left/a.txt"))
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)],
                                              ofItemAtPath: tree.url("right/a.txt").path)
        let result = await compare(tree)
        let actions = Dictionary(uniqueKeysWithValues: result.differences.map {
            ($0.id, FolderCompare.defaultAction(for: $0.kind, direction: .leftToRight, mirror: true))
        })
        let plan = FolderCompare.syncPlan(result.differences, actions: actions, left: tree.url("left"), right: tree.url("right"))
        // What Sync does: extras to the Trash first, then the copies, replacing what they meet.
        try await FileOps.trashInBackground(plan.trashLeft + plan.trashRight, undo: nil, copies: .live, history: .shared)
        let job = TransferQueue.shared.enqueue(moves: plan.toRight, destination: tree.url("right"), mode: .copy,
                                               options: .init(verify: true, clone: false), undo: nil, conflicts: .replace)
        await job.finished()
        let left = tree.snapshot().filter { $0.hasPrefix("left/") }.map { String($0.dropFirst(5)) }
        let right = tree.snapshot().filter { $0.hasPrefix("right/") }.map { String($0.dropFirst(6)) }
        #expect(right == left)
        #expect(tree.text("right/a.txt") == "changed")
        // The source side and everything beside the two folders are as they were.
        #expect(tree.text("left/sub/b.txt") == "left/sub/b.txt" && tree.text("elsewhere.txt") == "elsewhere.txt")
    }
}
