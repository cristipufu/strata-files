import AppKit
import CryptoKit
import Testing
@testable import Strata
@testable import StrataFiles
@testable import StrataModel
@testable import StrataSupport

@MainActor struct FileChecksumTests {
    private let sha256 = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    private let sha1 = "a9993e364706816aba3e25717850c26c9cd0d89d"
    private let md5 = "900150983cd24fb0d6963f7d28e17f72"

    @Test func publishedValuesAndPastedText() throws {
        let tree = try TestTree("abc", "empty")
        try Data().write(to: tree.url("empty"))
        let file = try #require(FileEntry(url: tree.url("abc")))
        let empty = try #require(FileEntry(url: tree.url("empty")))
        for (algorithm, hex) in [(FileChecksum.sha256, sha256), (.sha1, sha1), (.md5, md5)] {
            let actual = try algorithm.calculate([file], cancelled: { false }, progress: { _ in })
            #expect(actual == hex)
            let pasted = try #require(FileChecksum.expected(" \t" + hex.prefix(4).uppercased() + " " + hex.dropFirst(4) + "\n"))
            #expect(pasted.algorithm == algorithm && pasted.hex == actual)
        }
        for invalid in ["", " ", "0x" + md5, String(sha256.dropLast()), sha256 + "  file", String(repeating: "Ｇ", count: 32)] {
            #expect(FileChecksum.expected(invalid) == nil)
        }
        let digest = try FileChecksum.sha256.calculate([empty], cancelled: { false }, progress: { _ in })
        #expect(digest == "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
        #expect(tree.text("abc") == "abc")
    }

    @Test func boundedChunksErrorsCancellationAndReplacementNeverPublishAPrefix() throws {
        let tree = try TestTree("file", "link -> file", "directory/")
        let url = tree.url("file")
        let bytes = Data(repeating: 0x5a, count: 1024 * 1024 + 1)
        try bytes.write(to: url)
        let entry = try #require(FileEntry(url: url))
        var progress: [Double] = []
        let digest = try FileChecksum.sha256.calculate([entry], cancelled: { false }, progress: { progress.append($0) })
        #expect(progress.count > 1 && progress == progress.sorted() && progress.last == 1)
        #expect(digest == SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined())
        var cancelled = false
        #expect(throws: CancellationError.self) {
            try FileChecksum.md5.calculate([entry], cancelled: { cancelled }, progress: { _ in cancelled = true })
        }
        #expect(throws: POSIXError.self) {
            try FileChecksum.sha1.calculate([entry], cancelled: { false }, progress: { _ in }) { file, limit in
                if try file.offset() > 0 { throw POSIXError(.EIO) }
                return try FileRead.chunk(file, upToCount: limit)
            }
        }
        for name in ["link", "directory"] {
            let invalid = try #require(FileEntry(url: tree.url(name)))
            #expect(throws: (any Error).self) {
                try FileChecksum.sha256.calculate([invalid], cancelled: { false }, progress: { _ in })
            }
        }
        #expect(throws: (any Error).self) {
            try FileChecksum.sha256.calculate([entry], cancelled: { false }, progress: { _ in }) { file, limit in
                let data = try FileRead.chunk(file, upToCount: limit)
                if try file.offset() == limit { try bytes.write(to: url, options: .atomic) }
                return data
            }
        }
        #expect(throws: (any Error).self) {
            try FileChecksum.sha256.calculate([entry], cancelled: { false }, progress: { _ in })
        }
        #expect(try Data(contentsOf: url) == bytes)
    }

    @Test func batchEscapesNamesAndRejectsChangesToAnEarlierFile() throws {
        let tree = try TestTree("abc", "line\nbreak", "back\\slash")
        let names = ["abc", "line\nbreak", "back\\slash"]
        for name in names { try Data("abc".utf8).write(to: tree.url(name)) }
        let files = try names.map { name in try #require(FileEntry(url: tree.url(name))) }
        let lines = try FileChecksum.sha256.calculate(files, cancelled: { false }, progress: { _ in })
        #expect(lines == sha256 + "  abc\n\\" + sha256 + "  line\\nbreak\n\\" + sha256 + "  back\\\\slash")
        let first = files[0].url
        let second = files[1].fileNumber
        #expect(throws: POSIXError.self) {
            try FileChecksum.sha256.calculate(files, cancelled: { false }, progress: { _ in }) { file, limit in
                let data = try FileRead.chunk(file, upToCount: limit)
                if try FileIdentity.read(descriptor: file.fileDescriptor).inode == second {
                    try Data("xyz".utf8).write(to: first, options: .atomic)
                }
                return data
            }
        }
        #expect(tree.text("abc") == "xyz")
    }

    @Test func batchNamesALiteralDashAsAFileForShasum() throws {
        let tree = try TestTree("-", "-normal", "abc")
        let names = ["-", "-normal", "abc"]
        for name in names { try Data("abc".utf8).write(to: tree.url(name)) }
        let files = try names.map { name in try #require(FileEntry(url: tree.url(name))) }
        let lines = try FileChecksum.sha256.calculate(files, cancelled: { false }, progress: { _ in })
        #expect(lines == "\(sha256)  ./-\n\(sha256)  -normal\n\(sha256)  abc")
        #expect(tree.text("-") == "abc")
    }

    @Test func inspectorReadsOnlyWhenAskedAndForgetsThePreviousFile() async throws {
        let tree = try TestTree("abc", "next", "link -> abc")
        let env = try IndependentEnvironment()
        let inspector = InspectorViewController(services: env.services, previewScheduler: { _ in })
        _ = inspector.view
        defer { inspector.stopPreviewing(); withExtendedLifetime(env) {} }
        let view = inspector.checksum
        func select(_ names: String...) throws {
            let entries = try names.map { name in try #require(FileEntry(url: tree.url(name))) }
            inspector.show(entries: entries, folder: nil, folderSize: { _ in nil }, canMeasure: { _ in false })
        }
        func paste(_ text: String) {
            view.expected.stringValue = text
            view.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: view.expected))
        }
        try select("abc")
        #expect(inspector.checksumCard.isCollapsed && !inspector.checksumCard.isHidden && view.request.task == nil)
        try inspector.checksumCard.clickChevron()
        await view.request.task?.value
        #expect(view.value.stringValue == sha256)
        for count in 1...sha256.count { paste(String(sha256.prefix(count))) }
        #expect(view.picker.titleOfSelectedItem == "SHA-256" && view.value.stringValue == sha256)
        paste(sha256.uppercased())
        #expect(view.status.stringValue == String(localized: "Checksums match"))
        paste(String(repeating: "0", count: 64))
        #expect(view.status.stringValue == String(localized: "Checksums don’t match"))
        paste("invalid")
        #expect(view.status.stringValue == String(localized: "Invalid checksum"))
        paste(md5)
        #expect(view.status.stringValue.contains("MD5"))
        view.calculate.performClick(nil)
        #expect(view.picker.titleOfSelectedItem == "MD5")
        await view.request.task?.value
        #expect(view.value.stringValue == md5 && view.status.stringValue == String(localized: "Checksums match"))
        view.copy.performClick(nil)
        #expect(env.services.clipboard.pasteboard.string(forType: .string) == md5)
        view.calculate.performClick(nil)
        let old = try #require(view.request.task)
        try select("next")
        await old.value
        #expect(old.isCancelled && view.value.stringValue.isEmpty && view.expected.stringValue.isEmpty)
        #expect(view.request.task == nil && !inspector.checksumCard.isCollapsed)
        try select("link")
        #expect(inspector.checksumCard.isHidden)
        try select("abc", "next")
        #expect(inspector.checksumCard.isHidden)
        #expect(tree.text("abc") == "abc")
    }

    @Test func inspectorKeepsReadFailureVisibleUntilRetry() async throws {
        let tree = try TestTree("abc")
        let env = try IndependentEnvironment()
        let inspector = InspectorViewController(services: env.services, previewScheduler: { _ in })
        _ = inspector.view
        defer { inspector.stopPreviewing(); withExtendedLifetime(env) {} }
        let view = inspector.checksum
        let url = tree.url("abc"), parked = tree.url("parked")
        let entry = try #require(FileEntry(url: url))
        inspector.show(entries: [entry], folder: nil, folderSize: { _ in nil }, canMeasure: { _ in false })
        try FileManager.default.moveItem(at: url, to: parked)
        try inspector.checksumCard.clickChevron()
        let failed = try #require(view.request.task)
        await failed.value
        let error = String(localized: "This file couldn’t be read.")
        #expect(!view.status.isHidden && view.status.stringValue == error)
        view.expected.stringValue = sha256
        view.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: view.expected))
        #expect(!view.status.isHidden && view.status.stringValue == error)
        #expect(view.value.isHidden && view.copy.isHidden)

        try FileManager.default.moveItem(at: parked, to: url)
        view.calculate.performClick(nil)
        let retry = try #require(view.request.task)
        #expect(view.status.isHidden)
        await retry.value
        #expect(!view.status.isHidden && view.status.stringValue == String(localized: "Checksums match"))
        #expect(!view.value.isHidden && view.value.stringValue == sha256 && !view.copy.isHidden)
        #expect(tree.text("abc") == "abc")
    }

    @Test func contextMenuCopiesOnlyTheRequestedBatchAndPreservesNewerClipboardContents() async throws {
        let tree = try TestTree("abc", "other name", "folder/", "link -> abc")
        try Data("abc".utf8).write(to: tree.url("other name"))
        let fixture = try await BrowserSelectionFixture(tree.root)
        defer { fixture.owner.window?.close() }
        let browser = fixture.browser, clipboard = fixture.environment.services.clipboard
        func choice(_ algorithm: FileChecksum) throws -> NSMenuItem? {
            try fixture.selectionMenu().items.compactMap(\.submenu).flatMap(\.items).first {
                $0.action == #selector(BrowserViewController.copyChecksum(_:)) && $0.title == algorithm.rawValue
            }
        }
        browser.select([tree.url("abc"), tree.url("other name")])
        let item = try #require(try choice(.sha256))
        #expect(browser.validateMenuItem(item))
        browser.copyChecksum(item)
        await browser.commandWork?.value
        #expect(clipboard.pasteboard.string(forType: .string) == sha256 + "  abc\n" + sha256 + "  other name")
        browser.select([tree.url("abc")])
        #expect(!browser.validateMenuItem(item))
        let single = try #require(try choice(.sha1))
        browser.copyChecksum(single)
        await browser.commandWork?.value
        #expect(clipboard.pasteboard.string(forType: .string) == sha1)
        browser.copyChecksum(single)
        clipboard.copyText("newer")
        await browser.commandWork?.value
        #expect(clipboard.pasteboard.string(forType: .string) == "newer")
        browser.copyChecksum(single)
        #expect(browser.handle(.escape))
        await browser.commandWork?.value
        #expect(clipboard.pasteboard.string(forType: .string) == "newer")
        for name in ["folder", "link"] {
            browser.select([tree.url("abc"), tree.url(name)])
            #expect(try choice(.sha256) == nil)
        }
        #expect(tree.text("abc") == "abc")
    }
}
