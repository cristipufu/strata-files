import Foundation
import Testing
@testable import Strata
@testable import StrataFiles
@testable import StrataModel

struct OpenDirectoryTests {
    // Some shares derive a folder’s creation time from attributes that change with its contents.
    private func changeCreationTime(of url: URL) throws {
        let before = try #require(FileIdentity.read(url.path))
        let earlier = Date(timeIntervalSince1970: TimeInterval(before.birthSeconds - 3600))
        try FileManager.default.setAttributes([.creationDate: earlier], ofItemAtPath: url.path)
        let after = try #require(FileIdentity.read(url.path))
        try #require(before.device == after.device && before.inode == after.inode && before != after)
    }

    @Test func aChangedCreationTimeRequiresStableIdentifiersOnTheSameMount() throws {
        func identity(_ birth: Int, device: dev_t = 3, inode: ino_t = 2) -> FileIdentity {
            FileIdentity(device: device, inode: inode, birthSeconds: birth, birthNanoseconds: 0)
        }
        let opened = identity(1), changed = identity(2)
        try OpenDirectory.verifyContinuity(from: opened, to: opened) { throw POSIXError(.EIO) }
        try OpenDirectory.verifyContinuity(from: opened, to: changed) { true }
        #expect(throws: FileIdentity.Mismatch.self) {
            try OpenDirectory.verifyContinuity(from: opened, to: changed) { false }
        }
        #expect(throws: POSIXError(.EIO)) {
            try OpenDirectory.verifyContinuity(from: opened, to: changed) { throw POSIXError(.EIO) }
        }
        for other in [identity(2, device: 4), identity(2, inode: 3)] {
            #expect(throws: FileIdentity.Mismatch.self) {
                try OpenDirectory.verifyContinuity(from: opened, to: other) { true }
            }
        }
        #expect(throws: FileIdentity.Mismatch.self) {
            try OpenDirectory.verifyContinuity(from: identity(1, inode: 0), to: identity(2, inode: 0)) { true }
        }
    }

    @Test func aNonFileAddressCannotChooseTheLocalItemAtItsPath() throws {
        let tree = try TestTree("file", "sibling")
        var address = URLComponents()
        address.scheme = "test"
        address.host = "example.invalid"
        address.path = tree.url("file").path
        let url = try #require(address.url)
        #expect(throws: POSIXError(.EINVAL)) { _ = try ChosenFile(url) }
        #expect(tree.snapshot() == ["file", "sibling"])
    }

    @Test(arguments: [true, false])
    func deletingSiblingsSurvivesAChangeToTheParentsCreationTime(_ together: Bool) async throws {
        let tree = try TestTree("share/a", "share/b", "share/b.txt", "elsewhere/b")
        let first = tree.url("share/a"), second = tree.url("share/b")
        let plan = await Deletion.plan(together ? [first, second] : [first], copies: .live)
        try #require(plan.choices.first?.url == first)
        let firstDeletion = await Deletion.deleteAll([plan.choices[0]])
        try #require(firstDeletion.isEmpty)
        let remaining: [Deletion.Request]
        if together {
            remaining = Array(plan.choices.dropFirst())
        } else {
            remaining = await Deletion.plan([second], copies: .live).choices
        }
        try #require(remaining.map(\.url) == [second])
        try changeCreationTime(of: tree.url("share"))
        let failures = await Deletion.deleteAll(remaining)
        #expect(failures.isEmpty)
        #expect(tree.snapshot() == ["elsewhere/", "elsewhere/b", "share/", "share/b.txt"])
    }

    @Test(arguments: ["share/file", "share/file/child"])
    func aChangedParentTimestampDoesNotAuthorizeAChangedItem(_ selected: String) async throws {
        let tree = try TestTree(selected, "share/sibling")
        let before = tree.snapshot()
        let file = tree.url("share/file")
        let plan = await Deletion.plan([file], copies: .live)
        let chosen = try #require(plan.choices.first).chosen.get()
        try changeCreationTime(of: tree.url("share"))
        try changeCreationTime(of: file)
        #expect(chosen.identity != FileIdentity.read(file.path))
        let failures = await Deletion.deleteAll(plan.choices)
        #expect(failures.map(\.url) == [file])
        #expect(failures.first?.error is FileIdentity.Mismatch)
        #expect(tree.snapshot() == before)
    }

    @Test func aMovedParentIsRefusedEvenIfBothNamesStillReachTheSameFile() throws {
        let tree = try TestTree("share/file", "sibling")
        let file = tree.url("share/file")
        let chosen = try ChosenFile(file)
        try FileManager.default.moveItem(at: tree.url("share"), to: tree.url("moved"))
        try tree.add(["share/"])
        try FileManager.default.linkItem(at: tree.url("moved/file"), to: file)
        try #require(chosen.identity == FileIdentity.read(file.path))
        #expect(throws: FileIdentity.Mismatch.self) { try chosen.remove() }
        #expect(tree.snapshot() == ["moved/", "moved/file", "share/", "share/file", "sibling"])
    }

    @Test func recursiveDeletionChecksTheLiveDirectoryAfterRemovingChildren() throws {
        let tree = try TestTree("chosen/sub/file", "chosen/link -> ../outside", "outside/file", "sibling")
        let chosen = try ChosenFile(tree.url("chosen"))
        var listed: [String] = []
        try chosen.remove { fd in
            let children = try ChosenFile.entries(in: fd)
            let path = try #require(TestTree.path(of: fd))
            try #require([tree.url("chosen").path, tree.url("chosen/sub").path].contains(path))
            if path == tree.url("chosen/sub").path {
                // The outer folder has already passed its post-listing check.
                try changeCreationTime(of: tree.url("chosen"))
                try changeCreationTime(of: tree.url("chosen/sub"))
            }
            listed.append(path)
            return children
        }
        #expect(listed == [tree.url("chosen").path, tree.url("chosen/sub").path])
        #expect(tree.snapshot() == ["outside/", "outside/file", "sibling"])
    }

    @Test(arguments: [true, false])
    func movingAFolderDuringListingLeavesItsChildrenAndTheReplacementAlone(_ empty: Bool) throws {
        let contents = empty ? "chosen/" : "chosen/file"
        let tree = try TestTree(contents, "sibling")
        let chosen = try ChosenFile(tree.url("chosen"))
        #expect(throws: FileIdentity.Mismatch.self) {
            try chosen.remove { fd in
                let children = try ChosenFile.entries(in: fd)
                try FileManager.default.moveItem(at: tree.url("chosen"), to: tree.url("moved"))
                try tree.add([contents])
                return children
            }
        }
        let expected = empty ? ["chosen/", "moved/", "sibling"] : ["chosen/", "chosen/file", "moved/", "moved/file", "sibling"]
        #expect(tree.snapshot() == expected)
    }

    @Test(arguments: ["base", "base/chosen", "base/chosen/sub"], [true, false])
    func movingAnAncestorDuringListingStopsBeforeChangingTheMovedTree(_ ancestor: String, _ empty: Bool) throws {
        let deepest = "base/chosen/sub/deep"
        let tree = try TestTree(empty ? deepest + "/" : deepest + "/file", "outside/keep", "sibling")
        let chosen = try ChosenFile(tree.url("base/chosen"))
        var afterMove: [String]?
        #expect(throws: FileIdentity.Mismatch.self) {
            try chosen.remove { fd in
                let children = try ChosenFile.entries(in: fd)
                if TestTree.path(of: fd) == tree.url(deepest).path {
                    try FileManager.default.moveItem(at: tree.url(ancestor), to: tree.url("moved"))
                    try tree.add(["\(ancestor) -> outside"])
                    afterMove = tree.snapshot()
                }
                return children
            }
        }
        let expected = try #require(afterMove)
        #expect(tree.snapshot() == expected)
    }

    @Test func aDirectoryMustMatchExactlyWhenFirstOpened() throws {
        let tree = try TestTree("chosen/file", "sibling")
        let folder = tree.url("chosen")
        let chosen = try ChosenFile(folder)
        try changeCreationTime(of: folder)
        let parent = try ChosenFile.openDirectory(tree.root.path)
        defer { close(parent) }
        #expect(throws: FileIdentity.Mismatch.self) {
            _ = try OpenDirectory(in: parent, named: "chosen", matching: chosen.identity)
        }
        #expect(tree.snapshot() == ["chosen/", "chosen/file", "sibling"])
    }

    @Test func anInvalidListingIsRefusedBeforeDeletingItsFirstChild() throws {
        let tree = try TestTree("chosen/file", "chosen/nested/file", "sibling")
        let before = tree.snapshot()
        let chosen = try ChosenFile(tree.url("chosen"))
        let nested = try #require(FileIdentity.read(tree.url("chosen/nested/file").path))
        #expect(throws: POSIXError(.EINVAL)) {
            try chosen.remove { fd in
                let first = try FileIdentity.read(in: fd, named: "file")
                return [("file", first), ("nested/file", nested)]
            }
        }
        #expect(tree.snapshot() == before)
    }

    @Test func aMissingItemPreservesTheFilesystemErrorAndNeverRunsTheAction() throws {
        let tree = try TestTree("chosen", "sibling")
        let chosen = try ChosenFile(tree.url("chosen"))
        try FileManager.default.moveItem(at: chosen.url, to: tree.url("moved"))
        #expect(throws: POSIXError(.ENOENT)) { try chosen.remove() }
        #expect(throws: POSIXError(.ENOENT)) {
            try chosen.withParent { _, _, _ in Issue.record("Used a missing name") }
        }
        #expect(throws: POSIXError(.ENOENT)) {
            try chosen.withDescriptor { _, _ in Issue.record("Opened a missing item") }
        }
        #expect(tree.snapshot() == ["moved", "sibling"])
    }

    @Test func filesystemFailuresKeepTheirErrorAndNeverRetryTheRemoval() throws {
        let tree = try TestTree("parent/chosen/sub/file", "sibling")
        let chosen = try ChosenFile(tree.url("parent/chosen"))
        var opened: [Int32] = []
        #expect(throws: POSIXError(.ESTALE)) {
            try chosen.remove { fd in
                opened.append(fd)
                if opened.count == 1 { return try ChosenFile.entries(in: fd) }
                throw POSIXError(.ESTALE)
            }
        }
        #expect(opened.count == 2)
        for fd in opened {
            #expect(TestTree.path(of: fd)?.hasPrefix(tree.root.path + "/") != true)
        }
        try FileManager.default.moveItem(at: tree.url("parent"), to: tree.url("moved"))
        #expect(throws: POSIXError(.ENOENT)) { try chosen.remove() }
        #expect(tree.snapshot() == ["moved/", "moved/chosen/", "moved/chosen/sub/", "moved/chosen/sub/file", "sibling"])
    }

    @Test func readsAndMetadataEditsKeepTheirOriginalParentAcrossCreationTimeChanges() throws {
        let tree = try TestTree("parent/file", "parent/file.txt", "elsewhere/file")
        let file = tree.url("parent/file")
        let source = try FileReadSource(file)
        try changeCreationTime(of: tree.url("parent"))
        let opened = try source.open()
        defer { try? opened.close() }
        #expect(try opened.readToEnd() == Data("parent/file".utf8))
        try source.verify(opened)
        try FileInfoEditing.setComment("Selected", on: source.chosen)
        #expect(FileInfoEditing.comment(at: file.path) == "Selected")
        #expect(FileInfoEditing.comment(at: tree.url("parent/file.txt").path).isEmpty)
        #expect(FileInfoEditing.comment(at: tree.url("elsewhere/file").path).isEmpty)
        #expect(tree.snapshot() == ["elsewhere/", "elsewhere/file", "parent/", "parent/file", "parent/file.txt"])
    }
}
