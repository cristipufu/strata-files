import Foundation
import Testing
@testable import StrataConnections
@testable import StrataFiles
@testable import StrataModel

struct WebDAVPublishingTests {
    private func send(_ text: String, to path: String, through backend: WebDAVBackend, mayReplace: Bool,
                      stop: StopFlag = StopFlag()) async throws {
        let tree = try TestTree("local.txt")
        try Data(text.utf8).write(to: tree.url("local.txt"))
        try await backend.publish(tree.url("local.txt"), to: path, mayReplace: mayReplace, stop: stop, progress: { _ in })
        #expect(tree.snapshot() == ["local.txt"])
    }

    private func changed(_ edit: (inout [String: WebDAVVolume.Node]) -> Void) -> [String: WebDAVVolume.Node] {
        var expected = WebDAVVolume.entries
        edit(&expected)
        return expected
    }

    @Test func eachChangeTouchesOnlyItsOwnItem() async throws {
        let volume = WebDAVVolume(), backend = try volume.backend()
        try await backend.makeFolder("/new #1")
        #expect(volume.contents == changed { $0["/new #1"] = .folder })
        try await send("fresh", to: "/new #1/é 100%.txt", through: backend, mayReplace: false)
        #expect(volume.contents == changed { $0["/new #1"] = .folder; $0["/new #1/é 100%.txt"] = .file("fresh") })
        try await backend.rename("/new #1", to: "/docs/moved")
        #expect(volume.contents == changed { $0["/docs/moved"] = .folder; $0["/docs/moved/é 100%.txt"] = .file("fresh") })
        try await backend.remove("/docs")
        #expect(volume.contents == changed { $0["/docs"] = nil; $0["/docs/a"] = nil })
        try await backend.remove("/a")
        #expect(volume.contents == changed { $0["/docs"] = nil; $0["/docs/a"] = nil; $0["/a"] = nil })
    }

    @Test func refusalsComeBeforeAnyChange() async throws {
        let volume = WebDAVVolume(), backend = try volume.backend()
        for path in ["/", "//", "", "a", "/../a", "/docs/../a", "/a\r\nb"] {
            await #expect(throws: (any Error).self) { try await backend.remove(path) }
            await #expect(throws: (any Error).self) { try await backend.makeFolder(path) }
            await #expect(throws: (any Error).self) { try await backend.rename(path, to: "/free") }
            await #expect(throws: (any Error).self) { try await backend.rename("/a", to: path) }
            await #expect(throws: (any Error).self) { try await send("fresh", to: path, through: backend, mayReplace: true) }
        }
        await #expect(throws: POSIXError(.EINVAL)) { try await backend.rename("/docs", to: "/docs/inside") }
        await #expect(throws: POSIXError(.ENOENT)) { try await backend.rename("/missing", to: "/free") }
        await #expect(throws: POSIXError(.ENOENT)) { try await backend.remove("/missing") }
        await #expect(throws: RemoteError.exists("ab")) { try await backend.rename("/a", to: "/ab") }
        await #expect(throws: RemoteError.exists("docs2")) { try await backend.rename("/docs", to: "/docs2") }
        await #expect(throws: RemoteError.exists("a")) { try await send("fresh", to: "/a", through: backend, mayReplace: false) }
        await #expect(throws: RemoteError.exists("docs")) { try await send("fresh", to: "/docs", through: backend, mayReplace: true) }
        await #expect(throws: RemoteError.exists("docs")) { try await backend.makeFolder("/docs") }
        #expect(volume.changes.isEmpty && volume.contents == WebDAVVolume.entries)
    }

    @Test func aNameSpelledWithOtherBytesIsAnotherItem() async throws {
        let decomposed = "/e\u{301}", composed = "/\u{e9}"
        let entries: [String: WebDAVVolume.Node] = ["/": .folder, decomposed: .file("old")]
        let volume = WebDAVVolume(entries), backend = try volume.backend()
        await #expect(throws: WebDAVError.badResponse) { try await backend.remove(composed) }
        await #expect(throws: WebDAVError.badResponse) { try await backend.rename(composed, to: "/free") }
        await #expect(throws: WebDAVError.badResponse) { try await send("fresh", to: composed, through: backend, mayReplace: true) }
        #expect(volume.changes.isEmpty && volume.contents == entries)
        try await backend.remove(decomposed)
        #expect(volume.contents == ["/": .folder])
    }

    @Test func aListingKeepsNamesThatDifferOnlyInTheirBytes() throws {
        let items = ["/dav/", "/dav/%C3%A9", "/dav/e%CC%81"].map {
            "<d:response><d:href>\($0)</d:href><d:propstat><d:prop/><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>"
        }
        let answer = Data("<d:multistatus xmlns:d=\"DAV:\">\(items.joined())</d:multistatus>".utf8)
        let names = try WebDAVListing.entries(answer, folder: "/dav", relativeTo: URL(string: "https://server.invalid")).map { Array($0.name.utf8) }
        #expect(names == [Array("\u{e9}".utf8), Array("e\u{301}".utf8)])
    }

    @Test func aReplacementHappensOnlyWhenAskedAndLeavesNothingBehind() async throws {
        let volume = WebDAVVolume(), backend = try volume.backend()
        try await send("fresh", to: "/a", through: backend, mayReplace: true)
        #expect(volume.contents == changed { $0["/a"] = .file("fresh") })
        try await send("", to: "/a", through: backend, mayReplace: true)
        #expect(volume.contents == changed { $0["/a"] = .file("") })
    }

    @Test func anIncompleteUploadNeverReachesTheName() async throws {
        let full = WebDAVVolume { _, change in change.method == "PUT" ? .answer(507) : .perform }
        await #expect(throws: WebDAVError.status(507)) { try await send("fresh", to: "/a", through: full.backend(), mayReplace: true) }
        #expect(full.contents == WebDAVVolume.entries)
        // The server says it kept the file, but kept only part of it.
        let truncating = WebDAVVolume { volume, change in
            guard change.method == "PUT" else { return .perform }
            volume.put(.file("fr"), at: change.path)
            return .answer(201)
        }
        await #expect(throws: WebDAVError.changed) { try await send("fresh", to: "/a", through: truncating.backend(), mayReplace: true) }
        #expect(truncating.contents == WebDAVVolume.entries)
    }

    @Test func stoppingAnUploadKeepsTheOldFileAndRemovesThePart() async throws {
        let stop = StopFlag()
        let volume = WebDAVVolume { _, change in
            if change.method == "PUT" { stop.set() }
            return .perform
        }
        await #expect(throws: CancellationError.self) { try await send("fresh", to: "/a", through: volume.backend(), mayReplace: true, stop: stop) }
        #expect(volume.contents == WebDAVVolume.entries)
    }

    /// A move that may overwrite deletes a whole folder at its destination: the name can be taken after it was checked.
    @Test func whatTakesTheNameMeanwhileIsNeverReplaced() async throws {
        let arriving: @Sendable (WebDAVVolume, WebDAVVolume.Change) -> WebDAVVolume.Reply = { volume, change in
            if change.method == "MOVE", volume.contents["/free"] == nil {
                volume.put(.folder, at: "/free")
                volume.put(.file("theirs"), at: "/free/a")
            }
            return .perform
        }
        let expected = changed { $0["/free"] = .folder; $0["/free/a"] = .file("theirs") }
        let renaming = WebDAVVolume(onChange: arriving)
        await #expect(throws: RemoteError.exists("free")) { try await renaming.backend().rename("/docs", to: "/free") }
        #expect(renaming.contents == expected && renaming.changes.allSatisfy { $0.method != "MOVE" || $0.overwrite == "F" })
        let uploading = WebDAVVolume(onChange: arriving)
        await #expect(throws: RemoteError.exists("free")) { try await send("fresh", to: "/free", through: uploading.backend(), mayReplace: true) }
        #expect(uploading.contents == expected)
    }

    @Test func aFileChangedDuringTheUploadIsKept() async throws {
        let edited = WebDAVVolume { volume, change in
            if change.method == "PUT" { volume.put(.file("new"), at: "/a") }
            return .perform
        }
        await #expect(throws: WebDAVError.changed) { try await send("fresh", to: "/a", through: edited.backend(), mayReplace: true) }
        #expect(edited.contents == changed { $0["/a"] = .file("new") })
        // Changed at the last instant, between the check and the move that sets it aside: it's put back.
        for replacement in [WebDAVVolume.Node.file("newer"), .folder] {
            let raced = WebDAVVolume { volume, change in
                if change.method == "MOVE", change.path == "/a" {
                    volume.put(replacement, at: "/a")
                    if replacement == .folder { volume.put(.file("theirs"), at: "/a/inside") }
                }
                return .perform
            }
            await #expect(throws: WebDAVError.changed) { try await send("fresh", to: "/a", through: raced.backend(), mayReplace: true) }
            #expect(raced.contents == changed {
                $0["/a"] = replacement
                if replacement == .folder { $0["/a/inside"] = .file("theirs") }
            })
        }
    }

    @Test func aFailedReplacementPutsTheOldFileBack() async throws {
        let volume = WebDAVVolume { _, change in
            change.method == "MOVE" && change.path.contains(".strata-upload-") ? .answer(500) : .perform
        }
        await #expect(throws: WebDAVError.status(500)) { try await send("fresh", to: "/a", through: volume.backend(), mayReplace: true) }
        #expect(volume.contents == WebDAVVolume.entries)
        // The reply to setting it aside is lost, though the server did it.
        let dropping = WebDAVVolume { _, change in change.method == "MOVE" && change.path == "/a" ? .performThenDrop : .perform }
        await #expect(throws: URLError.self) { try await send("fresh", to: "/a", through: dropping.backend(), mayReplace: true) }
        #expect(dropping.contents == WebDAVVolume.entries)
    }

    @Test func whenTheOldFileCannotGoBackBothFilesStayAndAreNamed() async throws {
        let volume = WebDAVVolume { _, change in
            change.method == "MOVE" && change.path != "/a" ? .answer(500) : .perform
        }
        let recovery = try await #require(throws: SFTPEditRecovery.self) {
            try await send("fresh", to: "/a", through: volume.backend(), mayReplace: true)
        }
        #expect(volume.contents == changed {
            $0["/a"] = nil
            $0[recovery.previous] = .file("old")
            $0[recovery.staged] = .file("fresh")
        })
    }

    @Test func deletingAFileNeverTakesWhatReplacedIt() async throws {
        let volume = WebDAVVolume { volume, change in
            if change.method == "DELETE" {
                volume.put(.folder, at: "/a")
                volume.put(.file("theirs"), at: "/a/inside")
            }
            return .perform
        }
        await #expect(throws: WebDAVError.changed) { try await volume.backend().remove("/a") }
        #expect(volume.contents == changed { $0["/a"] = .folder; $0["/a/inside"] = .file("theirs") })
    }

    /// A redirect can name another item, so a change is never sent on to where one points.
    @Test func aChangeNeverFollowsARedirect() async throws {
        let volume = WebDAVVolume { _, change in change.path == "/a" ? .redirect("/ab") : .perform }
        await #expect(throws: (any Error).self) { try await volume.backend().remove("/a") }
        #expect(volume.changes.map(\.path) == ["/a"] && volume.contents == WebDAVVolume.entries)
    }

    @Test func aPartialFailureIsNotReportedAsDone() async throws {
        let body = """
            <d:multistatus xmlns:d="DAV:"><d:response><d:href>/dav/docs/</d:href><d:status>HTTP/1.1 424 Failed Dependency</d:status></d:response>
            <d:response><d:href>/dav/docs/a</d:href><d:status>HTTP/1.1 423 Locked</d:status></d:response></d:multistatus>
            """
        let volume = WebDAVVolume { _, _ in .answer(207, body) }, progress = RemoteChangeProgress()
        await #expect(throws: WebDAVError.status(423)) { try await volume.backend().remove("/docs", progress: progress) }
        await #expect(throws: WebDAVError.status(423)) { try await volume.backend().rename("/docs", to: "/free") }
        #expect(progress.snapshot.confirmed == 0)
    }

    @Test func aStoppedDeletionSendsNothing() async throws {
        let volume = WebDAVVolume(), progress = RemoteChangeProgress()
        progress.stop()
        await #expect(throws: CancellationError.self) { try await volume.backend().remove("/docs", progress: progress) }
        #expect(volume.changes.isEmpty && volume.contents == WebDAVVolume.entries)
    }

    @Test func aClosedConnectionSendsNothing() async throws {
        let volume = WebDAVVolume(), backend = try volume.backend()
        backend.close()
        await #expect(throws: CancellationError.self) { try await backend.remove("/a") }
        await #expect(throws: CancellationError.self) { try await backend.makeFolder("/free") }
        #expect(volume.changes.isEmpty)
    }

    // MARK: - Through the window's commands

    private func files(_ volume: WebDAVVolume, in tree: TestTree) throws -> (RemoteFiles, URL) {
        let server = try volume.server(), backend = try volume.backend()
        let copies = RemoteCopyStore(root: tree.root) { $0 == server.id ? server : nil }
        return (RemoteFiles(copies: copies, backends: { _ in backend }), copies.top(of: server.id))
    }

    @Test func theCommandsCreateMoveReplaceAndDeleteOnlyWhatIsChosen() async throws {
        let volume = WebDAVVolume(), cache = try TestTree(), local = try TestTree("sent/a", "a")
        let (files, top) = try files(volume, in: cache)
        _ = try await files.makeFolder(named: "made", in: top)
        _ = try await files.makeFile(named: "empty.txt", in: top.appending(path: "made"))
        _ = try await files.rename(top.appending(path: "ab"), to: "renamed")
        _ = try await files.move([top.appending(path: "docs2")], into: top.appending(path: "made"))
        _ = try await files.upload([local.url("sent")], into: top, stop: StopFlag(), progress: { _ in })
        var expected = changed {
            $0["/made"] = .folder; $0["/made/empty.txt"] = .file("")
            $0["/ab"] = nil; $0["/renamed"] = .file("other")
            $0["/docs2"] = nil; $0["/docs2/a"] = nil
            $0["/made/docs2"] = .folder; $0["/made/docs2/a"] = .file("outside")
            $0["/sent"] = .folder
        }
        expected["/sent/a"] = .file(try String(contentsOf: local.url("sent/a"), encoding: .utf8))
        #expect(volume.contents == expected)

        await #expect(throws: RemoteError.exists("a")) { try await files.upload([local.url("a")], into: top, stop: StopFlag(), progress: { _ in }) }
        #expect(volume.contents == expected)
        _ = try await files.upload([local.url("a")], into: top, replacing: ["a"], stop: StopFlag(), progress: { _ in })
        expected["/a"] = .file(try String(contentsOf: local.url("a"), encoding: .utf8))
        #expect(volume.contents == expected)

        // A folder and something in it, chosen together, are one deletion.
        try await files.delete([top.appending(path: "made"), top.appending(path: "made/empty.txt")])
        expected = expected.filter { $0.key != "/made" && !$0.key.hasPrefix("/made/") }
        #expect(volume.contents == expected)
        #expect(volume.changes.filter { $0 == .init(method: "DELETE", path: "/made/empty.txt", overwrite: nil) }.isEmpty)
        #expect(local.snapshot() == ["a", "sent/", "sent/a"])
    }

    @Test func aDeletionThatNamesTheTopChangesNothing() async throws {
        let volume = WebDAVVolume(), cache = try TestTree()
        let (files, top) = try files(volume, in: cache)
        await #expect(throws: POSIXError(.EPERM)) { try await files.delete([top.appending(path: "a"), top]) }
        #expect(volume.changes.isEmpty && volume.contents == WebDAVVolume.entries)
    }
}
