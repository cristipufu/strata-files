import AppKit
import StrataArchiveClient
import StrataArchives
import StrataDocumentText
import StrataModel
import Testing
@testable import StrataAI

@Suite(.archiveWorkerApp) struct PDFTextWorkerTests {
    private func request(for byteCount: Int) throws -> Data {
        try JSONEncoder().encode(PDFTextRequest(byteCount: byteCount, characters: 100, pages: 1, ocrPages: 0))
    }

    private func read(_ source: FileReadSource, size: Int, timeout: TimeInterval = 20,
                      limits: ArchiveService.Limits = .init()) async throws -> (Data, ArchiveService.Status) {
        let input = try request(for: size)
        return try await source.read(allowingMaterialization: false) { file in
            try await ReadWorker.send(.init(input), file: file, timeout: timeout, outputLimit: PDFText.outputLimit,
                                      worker: .pdf, limits: limits)
        }
    }

    @Test func aWorkerOverBudgetNeverFallsBackToParsingInStrata() async throws {
        let tree = try TestTree("first.pdf", "second.pdf")
        let bytes = try PDFPreviewFixture.data(text: "Readable in a fresh worker")
        let first = tree.url("first.pdf"), second = tree.url("second.pdf")
        try bytes.write(to: first)
        try bytes.write(to: second)
        let source = try FileReadSource(first)
        for limits in [ArchiveService.Limits(memory: 1), .init(cpu: .microseconds(1))] {
            let (output, status) = try await read(source, size: bytes.count, limits: limits)
            #expect(status == .limit && output.isEmpty)
        }
        let skipped = await TextExtractor.pdf(first, options: .init(maxCharacters: 1), limits: .init(memory: 1))
        #expect(skipped == nil)
        let next = try #require(await TextExtractor.extract(second))
        #expect(next.text.contains("Readable in a fresh worker"))
        #expect(try Data(contentsOf: first) == bytes && Data(contentsOf: second) == bytes)
        #expect(tree.snapshot() == ["first.pdf", "second.pdf"])
    }

    @Test func aWorkerRefusesASizeChangeBeforeParsingEvenAReadablePDF() async throws {
        let tree = try TestTree("file.pdf")
        let url = tree.url("file.pdf")
        let bytes = try PDFPreviewFixture.data(text: "Complete file")
        try bytes.write(to: url)
        let source = try FileReadSource(url)
        for size in [bytes.count - 1, bytes.count + 1] {
            let (output, status) = try await read(source, size: size)
            #expect(status == .unreadable && output.isEmpty)
        }
        #expect(await TextExtractor.extract(url)?.text == "Complete file")
        #expect(try Data(contentsOf: url) == bytes)
    }

    @Test func stoppingAReadEndsItsWorkerAndLeavesTheNextReadAvailable() async throws {
        let tree = try TestTree("stopped.pdf")
        let url = tree.url("stopped.pdf")
        let bytes = try PDFPreviewFixture.data(text: "Try again")
        try bytes.write(to: url)
        // The harness reports a timeout only after the service confirms the worker has ended.
        let (output, status) = try await read(FileReadSource(url), size: bytes.count, timeout: 0)
        #expect(status == .limit && output.isEmpty)
        #expect(await TextExtractor.extract(url)?.text == "Try again")
        #expect(try Data(contentsOf: url) == bytes)
    }

    @Test func requestsKeepPageAndCharacterLimitsAndSkipUnreadableInputs() async throws {
        let tree = try TestTree("pages.pdf", "broken.pdf", "empty.pdf", "alias.pdf -> pages.pdf")
        let bytes = try PDFPreviewFixture.data(pages: ["One", "Two", "Three"])
        let url = tree.url("pages.pdf")
        try bytes.write(to: url)
        try Data().write(to: tree.url("empty.pdf"))
        try bytes.prefix(30).write(to: tree.url("broken.pdf"))
        for name in ["broken.pdf", "empty.pdf", "alias.pdf"] {
            #expect(await TextExtractor.extract(tree.url(name)) == nil)
        }
        #expect(await TextExtractor.extract(url, options: .init(maxFileBytes: Int64(bytes.count - 1))) == nil)
        let pages = try #require(await TextExtractor.extract(url, options: .init(maxPDFPages: 2, maxFileBytes: Int64(bytes.count))))
        #expect(pages.text == "One\n\nTwo")
        #expect(pages.pageCount == 3 && pages.pageStarts.count == 2 && pages.truncated)
        let start = try #require(await TextExtractor.extract(url, options: .init(maxCharacters: 1)))
        #expect(start.text == "O" && start.pageStarts == [0] && start.truncated)
        let all = try #require(await TextExtractor.extract(url, options: .init(ocr: true)))
        #expect(all.source == .pdf && all.text == "One\n\nTwo\n\nThree" && !all.truncated)
        #expect(try Data(contentsOf: url) == bytes)
        #expect(tree.snapshot() == ["alias.pdf -> pages.pdf", "broken.pdf", "empty.pdf", "pages.pdf"])
    }

    @Test func cancellationAndAReplacedSourceCannotSupplyText() async throws {
        let tree = try TestTree("selected.pdf")
        let url = tree.url("selected.pdf")
        try PDFPreviewFixture.data(text: "Original").write(to: url)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await TextExtractor.pdf(url, options: .init())
        }
        #expect(await cancelled.value == nil)
        let source = try FileReadSource(url)
        let replacement = try PDFPreviewFixture.data(text: "Replacement")
        let request = try request(for: Int(source.size))
        await #expect(throws: POSIXError(.ESTALE)) {
            try await source.read(allowingMaterialization: false) { file in
                let result = try await ReadWorker.send(.init(request), file: file, timeout: 20, worker: .pdf)
                #expect(result.1 == .success)
                try replacement.write(to: url, options: .atomic)
                return result.0
            }
        }
        #expect(try Data(contentsOf: url) == replacement)
        #expect(tree.snapshot() == ["selected.pdf"])
    }
}
