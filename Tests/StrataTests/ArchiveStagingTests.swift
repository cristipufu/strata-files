import Foundation
import Testing
@testable import Strata
@testable import StrataFiles
@testable import StrataModel

@MainActor struct ArchiveStagingTests {
    @Test func localCompressionAndExtractionUsePrivateFoldersAndRemoveOnlyTheirOwnWork() async throws {
        let tree = try TestTree("input/file", "scratch/keep", "out/input.zip")
        let before = tree.snapshot()
        let environment = try IndependentEnvironment()
        let copies = environment.services.copies
        let input = tree.url("input"), temporary = tree.url("scratch"), destination = tree.url("out")
        let archive = tree.url("out/input.zip")
        try await TestWork.run {
            let compression = try Archiver.Compression([input], in: destination, copies: copies)
            let extraction = try Archiver.Extraction(archive, into: destination, copies: copies)
            let first = try ArchiveStagingDirectory(for: compression, temporaryDirectory: temporary)
            defer { first.remove() }
            let second = try ArchiveStagingDirectory(for: extraction, temporaryDirectory: temporary)
            defer { second.remove() }
            #expect(first.url != second.url)
            for directory in [first, second] {
                try #require(directory.url.deletingLastPathComponent().lexicallyStandardized.path == temporary.lexicallyStandardized.path)
                var info = stat()
                try #require(lstat(directory.url.path, &info) == 0)
                #expect(info.st_mode & S_IFMT == S_IFDIR && info.st_mode & 0o777 == 0o700)
                try Data("partial".utf8).write(to: directory.url.appending(path: "input.zip"))
            }
            #expect(second.contents.deletingLastPathComponent().path == second.url.path)
            first.remove()
            #expect(!FileManager.default.fileExists(atPath: first.url.path))
            try second.verify()
            #expect(try Data(contentsOf: second.url.appending(path: "input.zip")) == Data("partial".utf8))
        }
        #expect(tree.text("out/input.zip") == "out/input.zip")
        #expect(tree.snapshot() == before)
    }

    @Test(arguments: [false, true], [false, true])
    func aZIPNeverStagesInsideAnInputFolder(linkedInputParent: Bool, linkedTemporary: Bool) async throws {
        let tree = try TestTree("source/input/scratch/keep", "out/", "alias -> source", "linked -> source/input/scratch")
        let before = tree.snapshot()
        let environment = try IndependentEnvironment()
        let copies = environment.services.copies
        let input = tree.url(linkedInputParent ? "alias/input" : "source/input"), destination = tree.url("out")
        let temporary = tree.url(linkedTemporary ? "linked" : "source/input/scratch")
        try await TestWork.run {
            let selection = try Archiver.Compression([input], in: destination, copies: copies)
            #expect(throws: POSIXError(.EPERM)) {
                let staging = try ArchiveStagingDirectory(for: selection, temporaryDirectory: temporary)
                staging.remove()
            }
        }
        #expect(tree.snapshot() == before)
    }

    @Test(arguments: [false, true])
    func aReplacementAtTheStagingNameCannotBePublishedOrRemoved(link: Bool) async throws {
        let tree = try TestTree("input/file", "scratch/", "out/", "other/keep")
        let environment = try IndependentEnvironment()
        let copies = environment.services.copies
        let input = tree.url("input"), temporary = tree.url("scratch"), destination = tree.url("out")
        let parked = tree.url("parked"), other = tree.url("other")
        let name = try await TestWork.run {
            let selection = try Archiver.Compression([input], in: destination, copies: copies)
            let staging = try ArchiveStagingDirectory(for: selection, temporaryDirectory: temporary)
            let fm = FileManager.default
            try fm.moveItem(at: staging.url, to: parked)
            if link {
                try fm.createSymbolicLink(at: staging.url, withDestinationURL: other)
            } else {
                try fm.createDirectory(at: staging.url, withIntermediateDirectories: false)
                try Data("keep".utf8).write(to: staging.url.appending(path: "keep"))
            }
            #expect(throws: POSIXError(.ESTALE)) { try staging.verify() }
            staging.remove()
            return "scratch/" + staging.url.lastPathComponent
        }
        let replacement = link ? [name + " -> other"] : [name + "/", name + "/keep"]
        #expect(tree.text("other/keep") == "other/keep")
        #expect(tree.snapshot() == (["input/", "input/file", "other/", "other/keep", "out/", "parked/", "scratch/"] + replacement).sorted())
    }

    @Test(.archiveWorkerApp, arguments: ["APFS", "ExFAT"])
    func archivesOnAnotherVolumeKeepTheZIPAndItsExtractedFilesBesideTheirNeighbors(fileSystem: String) async throws {
        let volume = try await ScratchVolume.make(fileSystem: fileSystem)
        let tree = try TestTree("input/file", "other/keep")
        let environment = try IndependentEnvironment()
        let copies = environment.services.copies, input = tree.url("input")
        let destination = volume.root.appending(path: "out", directoryHint: .isDirectory)
        let neighbor = destination.appending(path: "input.zip")
        let zip = try await TestWork.run {
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
            try Data("keep".utf8).write(to: neighbor)
            let selection = try Archiver.Compression([input], in: destination, copies: copies)
            return try Archiver.compress(selection, password: nil, control: .init()).zip
        }
        #expect(zip.path == destination.appending(path: "input 2.zip").path)
        let survey = await Archiver.inspect(zip)
        #expect(survey.complete && !survey.encrypted && survey.entries >= 2)
        #expect(try Data(contentsOf: neighbor) == Data("keep".utf8))
        #expect(TestTree.listing(of: destination) == ["input 2.zip", "input.zip"])
        let extracted = try await TestWork.run {
            try Archiver.extract(zip, inspection: survey, into: destination, copies: copies, control: .init())
        }
        #expect(extracted.path == destination.appending(path: "input").path)
        #expect(try Data(contentsOf: extracted.appending(path: "file")) == Data("input/file".utf8))
        #expect(try Data(contentsOf: neighbor) == Data("keep".utf8))
        #expect(TestTree.listing(of: destination) == ["input 2.zip", "input.zip", "input/", "input/file"])
        #expect(tree.snapshot() == ["input/", "input/file", "other/", "other/keep"])
        await volume.eject()
    }
}
