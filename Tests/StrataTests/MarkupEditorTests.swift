import AppKit
import PDFKit
import ImageIO
import CNativeReaderTestSupport
import UniformTypeIdentifiers
import Testing
@testable import Strata
@testable import StrataFiles
@testable import StrataModel
@testable import StrataPreviews

@Suite(.archiveWorkerApp)
struct MarkupEditorTests {
    static func picture(width: Int = 140, height: Int = 80) throws -> Data {
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor.white)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let data = NSMutableData()
        let writer = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(writer, try #require(context.makeImage()), nil)
        try #require(CGImageDestinationFinalize(writer))
        return data as Data
    }

    private func stroke(page: Int = 0) throws -> MarkupAnnotation {
        try #require(MarkupAnnotation(page: page, points: [CGPoint(x: 0.1, y: 0.2), CGPoint(x: 0.9, y: 0.8)]))
    }

    @Test func markupPreservesOriginalPixelsAndAddsARealStrokeAtFullSize() async throws {
        let tree = try TestTree(), data = try Self.picture()
        let url = tree.url("picture.png")
        try data.write(to: url)
        let document = try await MarkupDocument.open(url, type: .png)
        let encoded = try await document.render([stroke()])
        let source = try #require(CGImageSourceCreateWithData(encoded as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(image.width == 140 && image.height == 80)
        let bitmap = NSBitmapImageRep(cgImage: image)
        let ink = try #require(bitmap.colorAt(x: 70, y: 40)?.usingColorSpace(.deviceRGB))
        let paper = try #require(bitmap.colorAt(x: 0, y: 0)?.usingColorSpace(.deviceRGB))
        #expect(ink.redComponent > ink.greenComponent)
        #expect(paper.redComponent > 0.99 && paper.greenComponent > 0.99)
        #expect(try Data(contentsOf: url) == data)
    }

    static func twoPagePDF() throws -> Data {
        let data = NSMutableData()
        var box = CGRect(x: 10, y: 20, width: 140, height: 80)
        let consumer = try #require(CGDataConsumer(data: data))
        let context = try #require(CGContext(consumer: consumer, mediaBox: &box, nil))
        for _ in 0..<2 {
            context.beginPDFPage(nil)
            context.setFillColor(CGColor.white)
            context.fill(box)
            context.endPDFPage()
        }
        context.closePDF()
        let document = try #require(PDFDocument(data: data as Data))
        let page = try #require(document.page(at: 1))
        page.rotation = 90
        return try #require(document.dataRepresentation())
    }

    @Test func markupOnARotatedPDFPageKeepsOtherPagesAndRepeatExportsIndependent() async throws {
        let tree = try TestTree(), bytes = try Self.twoPagePDF()
        let url = tree.url("pages.pdf")
        try bytes.write(to: url)
        let document = try await MarkupDocument.open(url, type: .pdf)
        #expect(document.pages == 2)
        let preview = try await document.image(on: 1)
        #expect(abs(Double(preview.width) / Double(preview.height) - 80.0 / 140.0) < 0.02)
        for _ in 0..<2 {
            let label = try #require(MarkupAnnotation(page: 1, text: "Check this", at: CGPoint(x: 0.1, y: 0.5)))
            let output = try await document.render([stroke(page: 1), label])
            let pdf = try #require(PDFDocument(data: output))
            #expect(pdf.pageCount == 2 && pdf.page(at: 0)?.annotations.isEmpty == true)
            let page = try #require(pdf.page(at: 1))
            #expect(page.rotation == 90 && page.annotations.count == 2)
            let ink = try #require(page.annotations.first { $0.type == "Ink" })
            #expect(page.annotations.contains { $0.type == "FreeText" && $0.contents == "Check this" })
            let path = try #require(ink.paths?.first)
            #expect(path.elementCount == 2)
            var relative = CGPoint.zero
            _ = path.element(at: 0, associatedPoints: &relative)
            let absolute = CGPoint(x: ink.bounds.minX + relative.x, y: ink.bounds.minY + relative.y)
            let reference = try #require(page.pageRef)
            let display = CGRect(x: 0, y: 0, width: 80, height: 140)
            let transform = reference.getDrawingTransform(.mediaBox, rect: display, rotate: 0, preserveAspectRatio: false)
            let visible = absolute.applying(transform)
            #expect(abs(visible.x - 8) < 0.1 && abs(visible.y - 28) < 0.1)
        }
        #expect(try Data(contentsOf: url) == bytes)
        await #expect(throws: (any Error).self) { try await document.image(on: 2) }
        #expect(MarkupAnnotation(page: 0, points: [.zero, CGPoint(x: CGFloat.nan, y: 1)]) == nil)
    }

    @Test func previewSavesOnlyTheEditedCopyAndRecordsUndoInItsOwnHistory() async throws {
        let tree = try TestTree("selected/", "elsewhere/", "out/", "out/note copy.png -> elsewhere/neighbor", "elsewhere/neighbor")
        let bytes = try Self.picture(), original = tree.url("selected/note.png")
        try bytes.write(to: original)
        try bytes.write(to: tree.url("elsewhere/note.png"))
        var windows = BrowserWindows.headless
        windows.chooseExportFolder = { _, _, done in done(tree.url("out")); return {} }
        let env = try PreviewEnvironment(tree, windows: windows), browser = BrowserViewController(services: env.services)
        let coordinator = env.services.previews
        defer { coordinator.close(); tree.removeFromTrash(history: env.services.files.history) }
        coordinator.show(try #require(FileEntry(url: original)), from: browser, present: false)
        let content = try #require(coordinator.content)
        content.perform(.markup)
        let editor = try #require(content.editor)
        await editor.loadingTask?.value
        editor.append([.zero, CGPoint(x: 1, y: 1)])
        #expect(editor.canUndoStroke)
        editor.undoLast()
        #expect(!editor.canUndoStroke)
        editor.append([.zero, CGPoint(x: 1, y: 1)])
        editor.saveCopy()
        await editor.savingTask?.value
        #expect(content.editor == nil)
        let output = tree.url("out/note copy 2.png")
        try #require(TestTree.listing(of: tree.url("out")).contains("note copy 2.png"))
        let encoded = try Data(contentsOf: output)
        #expect(!encoded.isEmpty && encoded != bytes)
        #expect(try Data(contentsOf: original) == bytes && Data(contentsOf: tree.url("elsewhere/note.png")) == bytes)
        #expect(tree.text("elsewhere/neighbor") == "elsewhere/neighbor")
        let history = env.services.files.history
        let record = try #require(history.entries.first)
        let undo = UndoManager()
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        try await history.undo(record, undoManager: undo)
        undo.endUndoGrouping()
        #expect(!FileManager.default.fileExists(atPath: output.path))
        undo.undo()
        await FileOps.undoWork?.value
        try #require(TestTree.listing(of: tree.url("out")).contains("note copy 2.png"), "Reversing the History action restores the exported copy")
        #expect(try Data(contentsOf: output) == encoded)
        try FileManager.default.moveItem(at: output, to: tree.url("out/kept"))
        try Data("replacement".utf8).write(to: output)
        let current = try #require(history.entries.first)
        await #expect(throws: (any Error).self) { try await history.undo(current, undoManager: nil) }
        #expect(tree.text("out/note copy 2.png") == "replacement" && tree.text("elsewhere/neighbor") == "elsewhere/neighbor")
    }

    @Test func exportRefusesStaleSourcesRedirectedFoldersAndPartialWrites() async throws {
        let tree = try TestTree("source", "out/", "other/", "sibling", "link -> other")
        let env = try PreviewEnvironment(tree)
        let source = try FileReadSource(tree.url("source"))
        let copies = env.services.copies
        #expect(throws: (any Error).self) {
            try PreviewExportDestination(folder: tree.url("link"), name: "source", extension: "png", copies: copies)
        }
        let destination = try PreviewExportDestination(folder: tree.url("out"), name: "source", extension: "png", copies: copies)
        await #expect(throws: (any Error).self) {
            try await destination.publish(from: source) { handle in
                try handle.write(contentsOf: Data([1]))
                throw CocoaError(.fileWriteOutOfSpace)
            }
        }
        #expect(TestTree.listing(of: tree.url("out")).isEmpty)
        let old = tree.url("old"), out = tree.url("out"), other = tree.url("other")
        await #expect(throws: (any Error).self) {
            try await destination.publish(from: source) { handle in
                try handle.write(contentsOf: Data([1]))
                try FileManager.default.moveItem(at: out, to: old)
                try FileManager.default.createSymbolicLink(at: out, withDestinationURL: other)
            }
        }
        #expect(TestTree.listing(of: old).isEmpty && TestTree.listing(of: other).isEmpty)
        let valid = try PreviewExportDestination(folder: other, name: "source", extension: "png", copies: copies)
        let url = tree.url("source")
        await #expect(throws: (any Error).self) {
            try await valid.publish(from: source) { handle in
                try handle.write(contentsOf: Data([1]))
                try Data("changed".utf8).write(to: url)
            }
        }
        #expect(TestTree.listing(of: other).isEmpty && tree.text("sibling") == "sibling")
    }

    @Test func nativeUndoAndRedoTrackTheExportAndRefuseAnUnrelatedReplacement() async throws {
        let tree = try TestTree("original", "out/", "out/sibling")
        let env = try PreviewEnvironment(tree), history = env.services.files.history
        defer { tree.removeFromTrash(history: history) }
        let source = try FileReadSource(tree.url("original"))
        let destination = try PreviewExportDestination(folder: tree.url("out"), name: "original", extension: "png", copies: env.services.copies)
        let receipt = try await destination.publish(from: source) { try $0.write(contentsOf: Data([42])) }
        let undo = UndoManager()
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        await FileOps.recordExport(receipt.url, identity: receipt.identity, undo: undo, copies: env.services.copies, history: history)
        undo.endUndoGrouping()
        undo.undo()
        await FileOps.undoWork?.value
        #expect(TestTree.listing(of: tree.url("out")) == ["sibling"])
        undo.redo()
        await FileOps.undoWork?.value
        #expect(try Data(contentsOf: receipt.url) == Data([42]))
        try FileManager.default.moveItem(at: receipt.url, to: tree.url("out/parked"))
        try Data([99]).write(to: receipt.url)
        undo.undo()
        await FileOps.undoWork?.value
        #expect(try Data(contentsOf: receipt.url) == Data([99]))
        #expect(tree.text("original") == "original" && tree.text("out/sibling") == "out/sibling")
    }

    @Test func aCancelledWriterAndAReadOnlyDestinationLeaveNoCopy() async throws {
        let tree = try TestTree("original", "out/")
        let env = try PreviewEnvironment(tree)
        let copies = env.services.copies
        try FileManager.default.createDirectory(at: copies.clipboardRoot, withIntermediateDirectories: true)
        let alias = tree.url("redirect")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: copies.clipboardRoot)
        try FileManager.default.createDirectory(at: copies.previewRoot, withIntermediateDirectories: true)
        for folder in [copies.clipboardRoot, alias, copies.previewRoot] {
            #expect(throws: (any Error).self) {
                try PreviewExportDestination(folder: folder, name: "original", extension: "png", copies: copies)
            }
        }
        let source = try FileReadSource(tree.url("original"))
        let destination = try PreviewExportDestination(folder: tree.url("out"), name: "original", extension: "png", copies: copies)
        let operation = Task {
            try await destination.publish(from: source) { handle in
                try handle.write(contentsOf: Data([1]))
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        await #expect(throws: CancellationError.self) { try await operation.value }
        #expect(TestTree.listing(of: tree.url("out")).isEmpty && tree.text("original") == "original")
    }

    @Test func nativeEditingAndSerializationExceptionsBecomeOrdinaryFailures() throws {
        for exporting in [false, true] {
            let error = try #require(STTestPDFEditException(exporting))
            #expect((error as NSError).domain != "TestNativeExceptionEscaped")
        }
    }

    @Test func malformedContentAndOverlongLabelsAreRefusedUpFront() async throws {
        let tree = try TestTree("broken.png", "broken.pdf", "alias.png -> broken.png")
        for (name, type) in [("broken.png", UTType.png), ("broken.pdf", .pdf), ("alias.png", .png)] {
            let url = tree.url(name)
            await #expect(throws: (any Error).self) { try await MarkupDocument.open(url, type: type) }
        }
        #expect(MarkupAnnotation(page: 0, text: String(repeating: "a", count: 257), at: .zero) == nil)
        #expect(MarkupAnnotation(page: 0, text: "two\nlines", at: .zero) == nil)
        #expect(MarkupAnnotation(page: 0, text: "note", at: CGPoint(x: -1, y: 1)) == nil)
    }

    @Test func providerRefreshPreservesMarkupUntilTheEditorCloses() async throws {
        let tree = try TestTree("copy/note.png")
        let url = tree.url("copy/note.png"), bytes = try Self.picture()
        let provider = PreviewTestProvider(root: tree.url("copy"), files: ["note.png": bytes])
        let environment = try PreviewEnvironment(tree, providers: [provider])
        let browser = BrowserViewController(services: environment.services), coordinator = environment.services.previews
        defer { coordinator.close() }
        coordinator.show(try #require(FileEntry(url: url)), from: browser, present: false)
        let content = try #require(coordinator.content)
        await content.providerContent.task?.value
        content.perform(.markup)
        let editor = try #require(content.editor)
        await editor.loadingTask?.value
        editor.append([.zero, CGPoint(x: 1, y: 1)])
        let generation = content.session.generation
        for _ in 0..<2 { NotificationCenter.default.post(name: .containerFilesFetched, object: [url]) }
        #expect(content.editor === editor && editor.canUndoStroke && content.session.generation == generation)
        content.endEditing()
        #expect(content.editor == nil && content.session.generation == generation + 1)
        #expect(content.fileView.shownURL == url && environment.services.files.history.entries.isEmpty)
        #expect(try Data(contentsOf: url) == bytes)
    }

    @Test func savingASliceWritesExactlyItsSelectedBytesAcrossChunkBoundaries() async throws {
        let tree = try TestTree("original", "out/sibling")
        let env = try PreviewEnvironment(tree)
        let source = try FileReadSource(tree.url("original"))
        let destination = try PreviewExportDestination(folder: tree.url("out"), name: "original", extension: "png", copies: env.services.copies)
        var buffer = Data([99, 98])
        buffer.append(Data(repeating: 42, count: 1 << 20))
        buffer.append(contentsOf: [1, 2, 3])
        let bytes = buffer.dropFirst(2).dropLast()
        try #require(bytes.startIndex != 0)
        let receipt = try await destination.publish(from: source, bytes: bytes)
        #expect(try Data(contentsOf: receipt.url) == bytes)
        #expect(tree.text("original") == "original" && tree.text("out/sibling") == "out/sibling")
    }

    @Test func choosingADestinationForAReplacedSourceReturnsAnErrorAndKeepsTheFolderEmpty() throws {
        let tree = try TestTree("original", "out/")
        var windows = BrowserWindows.headless
        var choose: ((URL?) -> Void)?
        windows.chooseExportFolder = { _, _, done in choose = done; return {} }
        let env = try PreviewEnvironment(tree, windows: windows)
        let source = try FileReadSource(tree.url("original"))
        let window = NSWindow(contentRect: .zero, styleMask: [], backing: .buffered, defer: true)
        let save = PreviewEditSave(files: env.services.files, windows: windows, undo: nil, suggestedFolder: nil) {
            (try? source.chosen.withParent { _, _, _ in true }) == true
        }
        var result: Result<URL?, Error>?
        save.choose(in: window, source: source, extension: "png", render: { Data([7]) }) { result = $0 }
        try FileManager.default.moveItem(at: source.chosen.url, to: tree.url("parked"))
        try Data("replacement".utf8).write(to: source.chosen.url)
        let finishChoosing = try #require(choose)
        finishChoosing(tree.url("out"))
        let reply = try #require(result)
        #expect(throws: POSIXError(.ESTALE)) { try reply.get() }
        #expect(save.task == nil && TestTree.listing(of: tree.url("out")).isEmpty)
        #expect(tree.text("parked") == "original" && tree.text("original") == "replacement")
    }

    @Test func closingTheEditorInvalidatesALateFolderChoice() async throws {
        let tree = try TestTree("out/")
        let url = tree.url("picture.png")
        try Self.picture().write(to: url)
        var windows = BrowserWindows.headless, pending: ((URL?) -> Void)?, cancelled = false
        windows.chooseExportFolder = { _, _, done in pending = done; return { cancelled = true } }
        let env = try PreviewEnvironment(tree, windows: windows), browser = BrowserViewController(services: env.services)
        let coordinator = env.services.previews
        coordinator.show(try #require(FileEntry(url: url)), from: browser, present: false)
        let content = try #require(coordinator.content)
        content.perform(.markup)
        let editor = try #require(content.editor)
        await editor.loadingTask?.value
        editor.append([.zero, CGPoint(x: 1, y: 1)])
        editor.saveCopy()
        let completion = try #require(pending)
        coordinator.close()
        completion(tree.url("out"))
        #expect(cancelled && editor.savingTask == nil && TestTree.listing(of: tree.url("out")).isEmpty)
    }
}
