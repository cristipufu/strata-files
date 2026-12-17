import Foundation
import Testing
@testable import Strata
@testable import StrataArchives
@testable import StrataFiles
@testable import StrataModel
@testable import StrataQueue

@Suite(.serialized) @MainActor struct ZIPCompressionTests {
    private struct ProtectedJob {
        let job: ArchiveJob
        weak var password: ZIPPassword?

        init(_ selection: Archiver.Compression, password text: String = "example") throws {
            let secret = try #require(try ZIPPassword(text))
            password = secret
            job = ArchiveJob(compressing: selection, password: secret, undo: nil)
        }
    }

    @Test func selectionKeepsExactSiblingSpellingsAndDropsOnlyDuplicatesAndChildren() {
        let paths = ["/tmp/base/ab", "/tmp/base/a/inner", "/tmp/base/a.txt", "/tmp/base/a", "/private/tmp/base/a",
                     "/tmp/base/\u{212B}", "/tmp/base/A\u{30A}", "/tmp/base/other/a"]
        let urls = paths.map { URL(filePath: $0, directoryHint: .notDirectory) }
        let outermost = FileOps.outermost(urls)
        #expect(outermost.map { Array($0.path.utf8) } == [0, 2, 3, 5, 6, 7].map { Array(paths[$0].utf8) })
        let root = URL(filePath: "/", directoryHint: .isDirectory)
        #expect(FileOps.outermost(urls + [root]) == [root])
    }

    @Test func longNamesKeepTheirExtensionAndAnOccupiedName() async throws {
        let name = String(repeating: "a", count: 255)
        let occupied = String(name.prefix(251)) + ".zip"
        let tree = try TestTree(name + "/file", occupied)
        let before = tree.snapshot()
        let environment = try IndependentEnvironment()
        let copies = environment.services.copies, input = tree.url(name)
        let archive = try await TestWork.run {
            try Archiver.compress([input], copies: copies, control: .init(), password: ZIPPassword("example"))
        }
        #expect(archive.lastPathComponent == String(name.prefix(249)) + " 2.zip")
        #expect(tree.text(occupied) == occupied)
        #expect(tree.snapshot() == (before + [archive.lastPathComponent]).sorted())
    }

    @Test func preparationStopsBetweenInputsAndRefusesAnInvalidBatchBeforeCreatingAnything() async throws {
        let tree = try TestTree("first/file", "second/file", "first/out/", "redirect -> first/out")
        let before = tree.snapshot()
        let environment = try IndependentEnvironment()
        let copies = environment.services.copies, items = [tree.url("first"), tree.url("second")]
        let inside = tree.url("first/out"), link = tree.url("redirect"), missing = tree.url("missing")
        try await TestWork.run {
            var checks = 0
            #expect(throws: CancellationError.self) {
                try Archiver.Compression(items, copies: copies, isCancelled: { checks += 1; return checks > 2 })
            }
            #expect(throws: POSIXError.self) { try Archiver.Compression(items, in: inside, copies: copies) }
            #expect(throws: POSIXError.self) { try Archiver.Compression(items, in: link, copies: copies) }
            #expect(throws: POSIXError.self) { try Archiver.Compression(items + [missing], copies: copies) }
            #expect(throws: Archiver.Failure.self) { try Archiver.Compression([], copies: copies) }
        }
        #expect(tree.snapshot() == before)
    }

    @Test(.archiveWorkerApp) func encryptedZIPMarksUnicodeNamesAndKeepsBothFilesWithTheSameName() async throws {
        let tree = try TestTree("one/猫.txt", "two/猫.txt", "out/")
        let before = tree.snapshot()
        let environment = try IndependentEnvironment()
        let queue = environment.services.transfers
        let copies = queue.copies, items = [tree.url("one/猫.txt"), tree.url("two/猫.txt")]
        let archive = try await TestWork.run {
            let locale = try #require(newlocale(LC_CTYPE_MASK, "C", nil))
            let original = uselocale(locale)
            defer { uselocale(original); freelocale(locale) }
            let zip = try Archiver.compress(items, copies: copies, control: .init(), password: ZIPPassword("sample"))
            #expect(String(cString: nl_langinfo(CODESET)) == "US-ASCII")
            return zip
        }
        // Bit 11 in the first local header's little-endian flags tells other ZIP tools to use UTF-8.
        let data = try Data(contentsOf: archive)
        try #require(data.count >= 8)
        #expect(data[7] & 0x08 != 0)
        let extract = ArchiveJob(.extract(archive, into: tree.url("out")), undo: nil) { _ in "sample" }
        queue.add(extract)
        await extract.finished()
        #expect(extract.state == .finished, "\(extract.errorMessage ?? "")")
        #expect(tree.text("out/Archive/猫.txt") == "one/猫.txt")
        #expect(tree.text("out/Archive/猫 2.txt") == "two/猫.txt")
        #expect(tree.snapshot() == (before + ["one/Archive.zip", "out/Archive/", "out/Archive/猫.txt", "out/Archive/猫 2.txt"]).sorted())
    }

    @Test(.archiveWorkerApp) func encryptedZIPRequiresTheExactPasswordAndPreservesOnlyTheSelectedTree() async throws {
        let tree = try TestTree("a/empty/", "a/notes.txt", "a/.hidden", "a/link -> ./notes.txt", "a/zero", "a.zip",
                                "ab/notes.txt", "other/a/notes.txt", "out/")
        let environment = try IndependentEnvironment()
        let queue = environment.services.transfers
        let contents = Data((0..<700_000).map { UInt8(truncatingIfNeeded: $0) })
        try contents.write(to: tree.url("a/notes.txt"))
        try Data().write(to: tree.url("a/zero"))
        let before = tree.snapshot()
        let inputs = [tree.url("a/notes.txt"), tree.url("a"), tree.url("a")]
        let copies = queue.copies
        let selection = try await TestWork.run { try Archiver.Compression(inputs, copies: copies) }
        #expect(selection.items == [tree.url("a")])
        let text = " café 🔑 "
        let request = try ProtectedJob(selection, password: text)
        let job = request.job
        queue.add(job)
        await job.finished()
        let archive = try #require(job.result, "\(job.errorMessage ?? "")")
        #expect(request.password == nil)
        #expect(archive.lastPathComponent == "a 2.zip")
        #expect(tree.text("a.zip") == "a.zip")
        #expect(queue.history.entries.map(\.created) == [[archive.path]])
        #expect(await Archiver.inspect(archive).encrypted)
        #expect(try Data(contentsOf: archive).range(of: Data(text.utf8)) == nil)
        let zipped = (before + ["a 2.zip"]).sorted()
        var prompts = 0
        let extract = ArchiveJob(.extract(archive, into: tree.url("out")), undo: nil) { challenge in
            #expect(challenge.retrying == (prompts > 0))
            #expect(tree.snapshot() == zipped)
            prompts += 1
            return prompts == 1 ? text.trimmingCharacters(in: .whitespaces) : text
        }
        queue.add(extract)
        await extract.finished()
        #expect(extract.state == .finished, "\(extract.errorMessage ?? "")")
        #expect(prompts == 2)
        #expect(try Data(contentsOf: tree.url("out/a/notes.txt")) == contents)
        #expect(tree.text("out/a/.hidden") == "a/.hidden")
        #expect(tree.snapshot() == (zipped + ["out/a/", "out/a/empty/", "out/a/notes.txt", "out/a/.hidden",
                                               "out/a/link -> ./notes.txt", "out/a/zero"]).sorted())
    }

    @Test func passwordLimitsMatchExtractAndNeverSilentlyDisableEncryption() throws {
        #expect(try ZIPPassword("") == nil)
        #expect(try ZIPPassword(" ") != nil)
        let longest = String(repeating: "é", count: 512)
        #expect(try ZIPPassword(longest) != nil)
        for invalid in [longest + "x", "part\0rest"] {
            #expect(throws: ArchiveReadError.password) { try ZIPPassword(invalid) }
        }
    }

    @Test func emptyInputsAndLinksNeverBecomeUnprotectedZIPsOrIncludeLinkTargets() async throws {
        let tree = try TestTree("empty/", "zero", "target/private", "link -> target")
        try Data().write(to: tree.url("zero"))
        let before = tree.snapshot()
        let environment = try IndependentEnvironment()
        let copies = environment.services.copies
        for item in ["empty", "zero", "link"] {
            let url = tree.url(item)
            await #expect(throws: Archiver.Failure.self) {
                try await TestWork.run {
                    try Archiver.compress([url], copies: copies, control: .init(), password: ZIPPassword("example"))
                }
            }
        }
        #expect(tree.text("target/private") == "target/private")
        #expect(tree.snapshot() == before)
    }

    @Test func preparedCompressionRefusesReplacedSourcesAndDestinations() async throws {
        let environment = try IndependentEnvironment()
        let queue = environment.services.transfers
        let copies = queue.copies
        for path in ["source", "out"] {
            let tree = try TestTree("source/one", "replacement/other", "out/keep")
            let input = tree.url("source"), destination = tree.url("out")
            let selection = try await TestWork.run { try Archiver.Compression([input], in: destination, copies: copies) }
            try FileManager.default.moveItem(at: tree.url(path), to: tree.url("parked"))
            try tree.add(["\(path) -> replacement"])
            let before = tree.snapshot()
            let request = try ProtectedJob(selection)
            let job = request.job
            queue.add(job)
            await job.finished()
            #expect(request.password == nil && job.state == .failed && job.result == nil && queue.history.entries.isEmpty)
            #expect(tree.snapshot() == before && tree.text("replacement/other") == "replacement/other")
        }
    }

    @Test func stoppedJobsReleaseThePasswordAndPublishNothing() async throws {
        let tree = try TestTree("folder/data", "folder.zip")
        let before = tree.snapshot()
        let environment = try IndependentEnvironment()
        let queue = environment.services.transfers
        let copies = queue.copies, input = tree.url("folder")
        let selection = try await TestWork.run { try Archiver.Compression([input], copies: copies) }
        for running in [false, true] {
            let request = try ProtectedJob(selection)
            let job = request.job
            #expect(request.password != nil)
            if running { queue.add(job) }
            job.cancel()
            await job.finished()
            #expect(request.password == nil && job.state == .cancelled && job.result == nil)
            #expect(queue.history.entries.isEmpty && tree.snapshot() == before)
        }
    }

    @Test func interruptedReadsNeverPublishAPartialZIP() async throws {
        let tree = try TestTree("data", "data.zip", "data 2.zip -> nearby", "nearby")
        let before = tree.snapshot()
        let environment = try IndependentEnvironment()
        let copies = environment.services.copies, file = tree.url("data")
        try await TestWork.run {
            let selection = try Archiver.Compression([file], copies: copies)
            let password = try #require(try ZIPPassword("example"))
            let control = Archiver.Control()
            #expect(throws: CancellationError.self) {
                try Archiver.compress(selection, password: password, control: control) { handle, _ in
                    #expect(!control.isCancelled)
                    let chunk = try handle.read(upToCount: 1)
                    control.cancel()
                    return chunk
                }
            }
            #expect(throws: POSIXError(.EIO)) {
                try Archiver.compress(selection, password: password, control: .init()) { handle, _ in
                    guard try handle.offset() == 0 else { throw POSIXError(.EIO) }
                    return try handle.read(upToCount: 1)
                }
            }
            #expect(throws: POSIXError(.ESTALE)) {
                try Archiver.compress(selection, password: password, control: .init()) { _, _ in nil }
            }
        }
        #expect(tree.text("data") == "data" && tree.text("data.zip") == "data.zip" && tree.text("nearby") == "nearby")
        #expect(tree.snapshot() == before)
    }

    @Test func redirectingTheDestinationWhileWritingDoesNotPublishToEitherFolder() async throws {
        let tree = try TestTree("data", "out/keep", "replacement/untouched")
        let environment = try IndependentEnvironment()
        let copies = environment.services.copies, file = tree.url("data")
        let folder = tree.url("out"), parked = tree.url("parked")
        try await TestWork.run {
            let selection = try Archiver.Compression([file], in: folder, copies: copies)
            let password = try #require(try ZIPPassword("example"))
            #expect(throws: POSIXError(.ESTALE)) {
                try Archiver.compress(selection, password: password, control: .init()) { handle, count in
                    if try handle.offset() == 0 {
                        try FileManager.default.moveItem(at: folder, to: parked)
                        try FileManager.default.createSymbolicLink(atPath: folder.path, withDestinationPath: "replacement")
                    }
                    return try handle.read(upToCount: count)
                }
            }
        }
        #expect(tree.snapshot() == ["data", "out -> replacement", "parked/", "parked/keep", "replacement/", "replacement/untouched"])
        #expect(tree.text("parked/keep") == "out/keep" && tree.text("replacement/untouched") == "replacement/untouched")
    }

    @Test func separateZIPsHaveIndependentUndoAndHistoryThatLeaveReplacementsAlone() async throws {
        let tree = try TestTree("one/file", "one.zip", "other/one/file", "two/file", "two.txt")
        let before = tree.snapshot()
        let environment = try IndependentEnvironment()
        let queue = environment.services.transfers
        let copies = queue.copies, items = [tree.url("one"), tree.url("two")]
        let selection = try await TestWork.run { try Archiver.Compression(items, copies: copies) }
        let undo = UndoManager()
        undo.groupsByEvent = false
        for group in selection.groups(separately: true) {
            undo.beginUndoGrouping()
            let job = ArchiveJob(compressing: group, password: try ZIPPassword("example"), undo: undo)
            queue.add(job)
            await job.finished()
            undo.endUndoGrouping()
            try #require(job.state == .finished)
        }
        let one = tree.url("one 2.zip"), two = tree.url("two.zip")
        let identities = try [one, two].map { try #require(FileIdentity.read($0.path)) }
        defer { TestTree.removeFromTrash(matching: identities) }
        let both = (before + ["one 2.zip", "two.zip"]).sorted()
        #expect(tree.snapshot() == both)
        undo.undo()
        await FileOps.undoWork?.value
        #expect(tree.snapshot() == (before + ["one 2.zip"]).sorted())
        undo.redo()
        await FileOps.undoWork?.value
        #expect(tree.snapshot() == both)
        let history = OperationLog(storage: environment.storage, copies: copies)
        let first = try #require(history.entries.first { $0.created == [one.path] })
        let second = try #require(history.entries.first { $0.created == [two.path] })
        try FileManager.default.moveItem(at: two, to: tree.url("parked"))
        try tree.add(["two.zip"])
        undo.undo()
        await FileOps.undoWork?.value
        await #expect(throws: (any Error).self) { try await history.undo(second, undoManager: nil) }
        try await history.undo(first, undoManager: nil)
        #expect(tree.text("two.zip") == "two.zip" && tree.text("one.zip") == "one.zip")
        #expect(tree.snapshot() == (before + ["parked", "two.zip"]).sorted())
    }
}
