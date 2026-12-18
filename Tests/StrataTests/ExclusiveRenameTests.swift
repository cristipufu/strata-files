import Foundation
import Testing
@testable import StrataFiles
@testable import StrataModel

/// Exercise the no-exclusive-rename path on a local disk as well as on real ExFAT images.
struct ExclusiveRenameTests {
    @Test(arguments: ["file", "directory", "link", "filled", "source"])
    func aReservationNeverAuthorizesAReplacement(_ change: String) throws {
        let directory = change == "directory"
        let tree = try TestTree(directory ? "in/item/keep" : "in/item", "out/other", "safe/keep")
        let from = try ChosenFile.openDirectory(tree.url("in").path)
        defer { close(from) }
        let to = try ChosenFile.openDirectory(tree.url("out").path)
        defer { close(to) }
        let original = try FileIdentity.read(in: from, named: "item")
        let destination = tree.url("out/new")
        var protected: [String] = []
        #expect(throws: POSIXError(.ESTALE)) {
            try ExclusiveRename.move("item", in: from, to: "new", in: to, expected: original, using: nil, afterReservation: {
                switch change {
                case "source":
                    try FileManager.default.moveItem(at: tree.url("in/item"), to: tree.url("saved"))
                    try tree.add(["in/item"])
                case "filled":
                    let file = try FileHandle(forWritingTo: destination)
                    defer { try? file.close() }
                    try file.write(contentsOf: Data("keep".utf8))
                default:
                    try FileManager.default.moveItem(at: destination, to: tree.url("reservation"))
                    switch change {
                    case "link": try tree.add(["out/new -> safe"])
                    case "directory": try tree.add(["out/new/"])
                    default: try tree.add(["out/new"])
                    }
                }
                protected = tree.snapshot()
            })
        }
        if change == "source" { protected.removeAll { $0 == "out/new" } }
        if change == "filled" { #expect(tree.text("out/new") == "keep") }
        #expect(tree.snapshot() == protected && tree.text("safe/keep") == "safe/keep")
    }

    @Test(arguments: [false, true])
    func reservationCleanupOwnsOnlyAnEmptyItem(folder: Bool) throws {
        let tree = try TestTree(folder ? "item/file" : "item", "other/keep")
        let before = tree.snapshot(), parent = try ChosenFile.openDirectory(tree.root.path)
        defer { close(parent) }
        #expect(throws: CancellationError.self) {
            try ExclusiveRename.move("item", in: parent, to: "new", in: parent, expected: nil, using: nil, afterReservation: {
                throw CancellationError()
            })
        }
        #expect(tree.snapshot() == before)
    }

    @Test func aReplacedSourceCannotUseItsPreviousIdentity() throws {
        let tree = try TestTree("a", "ab", "next")
        let parent = try ChosenFile.openDirectory(tree.root.path)
        defer { close(parent) }
        let identity = try FileIdentity.read(in: parent, named: "a")
        try FileManager.default.moveItem(at: tree.url("a"), to: tree.url("original"))
        try FileManager.default.moveItem(at: tree.url("next"), to: tree.url("a"))
        let before = tree.snapshot()
        for exclusive in [true, false] {
            #expect(throws: POSIXError(.ESTALE)) {
                try ExclusiveRename.move("a", in: parent, to: "new", in: parent, expected: identity,
                                         using: exclusive ? ExclusiveRename.native : nil)
            }
        }
        #expect(tree.snapshot() == before && tree.text("a") == "next")
    }

    @Test func occupiedNamesAreNeverReplacedAcrossEitherPath() throws {
        let tree = try TestTree("a", "ab", "folder/child", "out/a", "out/folder/", "out/dangling -> missing", "out/link -> folder")
        let before = tree.snapshot()
        for exclusive in [true, false] {
            for (name, taken) in [("a", "a"), ("a", "dangling"), ("folder", "folder"), ("folder", "link")] {
                let code = TransferEngine.rename(tree.url(name), to: tree.url("out/" + taken), supportsExclusiveRename: exclusive)
                #expect(code != 0)
                #expect(tree.snapshot() == before)
            }
        }
        #expect(tree.text("out/a") == "out/a" && tree.text("a") == "a")
    }
}
