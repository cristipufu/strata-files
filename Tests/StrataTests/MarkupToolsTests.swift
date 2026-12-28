import AppKit
import CNativeReaders
import PDFKit
import ImageIO
import UniformTypeIdentifiers
import Testing
@testable import Strata
@testable import StrataModel
@testable import StrataPreviews

@Suite struct MarkupToolsTests {
    private let a = CGPoint(x: 0.1, y: 0.2)
    private let b = CGPoint(x: 0.7, y: 0.5)

    private func sample(_ type: UTType, orientation: Int = 1, depth: Int = 8) throws -> Data {
        let w = 101, h = 57, row = w * depth / 2
        let data = Data((0..<(row * h)).map { UInt8(truncatingIfNeeded: $0 * 71 + $0 / 27) })
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue | (depth == 16 ? CGBitmapInfo.byteOrder16Big.rawValue : 0))
        let provider = try #require(CGDataProvider(data: data as CFData))
        let image = try #require(CGImage(width: w, height: h, bitsPerComponent: depth, bitsPerPixel: depth * 4, bytesPerRow: row,
                                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info,
                                        provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let bytes = NSMutableData()
        let writer = try #require(CGImageDestinationCreateWithData(bytes, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(writer, image, [kCGImagePropertyOrientation: orientation] as CFDictionary)
        try #require(CGImageDestinationFinalize(writer))
        return bytes as Data
    }

    private func decode(_ data: Data) throws -> CGImage {
        let src = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        return try #require(CGImageSourceCreateImageAtIndex(src, 0, nil))
    }

    @Test func previewReuseRequiresTheSameFileAndContentStamp() async throws {
        let tree = try TestTree(), url = tree.url("picture.png")
        let bytes = try MarkupEditorTests.picture()
        try bytes.write(to: url)
        let first = try await StillImageReader.read(url)
        let cached = MarkupPreview(stamp: first.stamp, image: first.overview)
        let current = try await MarkupDocument.open(url, type: .png)
        let reused = try await current.load(0, preview: cached)
        #expect(reused.0 === first.overview)
        try MarkupEditorTests.picture(width: 220, height: 118).write(to: url)
        let changed = try await MarkupDocument.open(url, type: .png)
        let other = try await changed.load(0, preview: cached)
        #expect(other.0.width == 220 && other.0.height == 118)
    }

    @Test func fourPNGTurnsPreserveAlphaAndEverySample() async throws {
        let tree = try TestTree()
        let url = tree.url("source.png")
        for depth in [8, 16] {
            var bytes = try sample(.png, depth: depth)
            let original = try decode(bytes)
            for i in 1...4 {
                try bytes.write(to: url)
                let document = try await MarkupDocument.open(url, type: .png)
                var sheet = MarkupSheet()
                sheet.rotate(clockwise: true)
                bytes = try await document.render([0: sheet], jpeg: false)
                let image = try decode(bytes)
                #expect(image.width == (i.isMultiple(of: 2) ? 101 : 57))
                #expect(image.bitsPerComponent == depth)
                #expect(image.alphaInfo == original.alphaInfo)
            }
            let final = try decode(bytes)
            let before = try #require(original.dataProvider?.data)
            let after = try #require(final.dataProvider?.data)
            #expect((before as Data) == (after as Data))
        }
    }

    @Test func rotationComposesMirroringWithoutRecompressingJPEG() async throws {
        let tree = try TestTree()
        let url = tree.url("source.jpg")
        let clockwise = [6, 7, 8, 5, 2, 3, 4, 1]
        for orientation in 1...8 {
            let bytes = try sample(.jpeg, orientation: orientation)
            try bytes.write(to: url)
            let document = try await MarkupDocument.open(url, type: .jpeg)
            var sheet = MarkupSheet()
            sheet.rotate(clockwise: true)
            let output = try await document.render([0: sheet], jpeg: true)
            let src = try #require(CGImageSourceCreateWithData(output as CFData, nil))
            let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any]
            #expect((props?[kCGImagePropertyOrientation as String] as? Int ?? 1) == clockwise[orientation - 1])
            let marker = Data([0xff, 0xdb])
            let start = try #require(bytes.range(of: marker))
            let rotated = try #require(output.range(of: marker))
            #expect(bytes[start.lowerBound...] == output[rotated.lowerBound...])
            #expect(try Data(contentsOf: url) == bytes)
        }
    }

    @Test func nativeAnnotationsReopenWithoutDuplicationAndKeepFontAndPageGeometry() async throws {
        let tree = try TestTree()
        let url = tree.url("pages.pdf")
        try MarkupEditorTests.twoPagePDF().write(to: url)
        var sheet = MarkupSheet()
        for kind in [MarkupAnnotation.Kind.line, .arrow, .rectangle, .ellipse, .draw] {
            var item = try #require(MarkupAnnotation(page: 1, points: [a, b], kind: kind))
            if kind.canFill { item.fill = CGColor.white }
            sheet.items.append(item)
        }
        var label = try #require(MarkupAnnotation(page: 1, text: "Hello", at: a))
        label.fontName = "Helvetica-Bold"
        label.fontSize = 0.08
        sheet.items.append(label)
        sheet.rotate(clockwise: true)
        for word in ["Hello", "Changed"] {
            sheet.items[5].text = word
            let document = try await MarkupDocument.open(url, type: .pdf)
            let bytes = try await document.render([1: sheet], jpeg: false)
            let page = try #require(PDFDocument(data: bytes)?.page(at: 1))
            #expect(page.rotation == 180)
            #expect(page.annotations.count == 6)
            try bytes.write(to: url)
            let reopened = try await MarkupDocument.open(url, type: .pdf)
            let (_, restored) = try await reopened.load(1)
            try #require(restored.items.count == 6)
            #expect(restored.items.map(\.kind) == sheet.items.map(\.kind))
            let text = restored.items[5]
            #expect(text.text == word && text.fontName == label.fontName)
            #expect(abs(text.fontSize - label.fontSize) < 0.001)
            #expect(text.textTurns == 1)
            for (saved, actual) in zip(sheet.items, restored.items) {
                #expect(abs(saved.extent.minX - actual.extent.minX) < 0.002)
                #expect(abs(saved.extent.minY - actual.extent.minY) < 0.002)
                if saved.kind.canFill { #expect(actual.fill != nil) }
            }
            sheet = restored
        }
    }

    @Test func aReassignedPDFNameKeepsOnlyStrataMarksEditable() async throws {
        let tree = try TestTree(), url = tree.url("renamed.pdf")
        try MarkupEditorTests.twoPagePDF().write(to: url)
        let document = try await MarkupDocument.open(url, type: .pdf)
        let rect = try #require(MarkupAnnotation(page: 0, points: [a, b], kind: .rectangle))
        let bytes = try await document.render([rect])
        let pdf = try #require(PDFDocument(data: bytes))
        let page = try #require(pdf.page(at: 0))
        let ours = try #require(page.annotations.first)
        try #require(ours.setValue(UUID().uuidString, forAnnotationKey: .name))
        let other = PDFAnnotation(bounds: ours.bounds, forType: .square, withProperties: nil)
        other.contents = "Keep this annotation"
        page.addAnnotation(other)
        try #require(pdf.dataRepresentation()).write(to: url)

        let reopened = try await MarkupDocument.open(url, type: .pdf)
        let (_, sheet) = try await reopened.load(0)
        #expect(sheet.items.map(\.kind) == [.rectangle])
        let deleted = try await reopened.render([0: MarkupSheet()], jpeg: false)
        let copy = try #require(PDFDocument(data: deleted)?.page(at: 0))
        #expect(copy.annotations.map(\.contents) == ["Keep this annotation"])
    }

    @Test func onlyLegacyStrataNamesWithAValidIdentifierAreImported() throws {
        let document = try #require(PDFDocument(data: MarkupEditorTests.twoPagePDF()))
        let page = try #require(document.page(at: 0))
        func square(_ identifier: String) throws -> PDFAnnotation {
            let item = PDFAnnotation(bounds: CGRect(x: 25, y: 30, width: 20, height: 20), forType: .square, withProperties: nil)
            page.addAnnotation(item)
            try #require(item.setValue("Strata-1-" + identifier, forAnnotationKey: .name))
            return item
        }
        let legacy = try square(UUID().uuidString)
        let unrelated = try square(String(repeating: "x", count: 36))
        let future = try square(UUID().uuidString)
        try #require(future.setValue(2, forAnnotationKey: PDFAnnotationKey(rawValue: "/StrataMarkupVersion")))
        let marks = try STPDFReader.open(document).takeMarkup(0)
        #expect(marks.map(\.kind) == ["rectangle"])
        #expect(!page.annotations.contains(legacy))
        #expect(page.annotations.contains(unrelated) && page.annotations.contains(future))
    }

    @Test func masksReplacePixelsAfterRotationAndBlackAlwaysWins() async throws {
        let tree = try TestTree()
        let url = tree.url("test.png")
        try sample(.png).write(to: url)
        let document = try await MarkupDocument.open(url, type: .png)
        var sheet = MarkupSheet()
        sheet.items = [
            try #require(MarkupAnnotation(page: 0, points: [a, b], kind: .redact)),
            try #require(MarkupAnnotation(page: 0, points: [.zero, CGPoint(x: 1, y: 1)], kind: .pixelate)),
            try #require(MarkupAnnotation(page: 0, points: [a, b], kind: .arrow))
        ]
        sheet.rotate(clockwise: true)
        let output = try await document.render([0: sheet], jpeg: false)
        let pixels = NSBitmapImageRep(cgImage: try decode(output))
        #expect(pixels.pixelsWide == 57 && pixels.pixelsHigh == 101)
        let samples = try (1...3).map { try #require(pixels.colorAt(x: $0, y: 2)) }
        #expect(samples[0] == samples[1] && samples[1] == samples[2])
        for x in 11...28 {
            for y in 10...70 {
                let c = try #require(pixels.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB))
                try #require(c.redComponent == 0 && c.greenComponent == 0 && c.blueComponent == 0 && c.alphaComponent == 1)
            }
        }
        #expect(MarkupAnnotation(page: 0, points: [a, a], kind: .redact) == nil)
    }

    @Test func masksRebuildPDFWithOnlySanitizedPageImages() async throws {
        let tree = try TestTree(), url = tree.url("secret.pdf")
        let data = NSMutableData()
        let consumer = try #require(CGDataConsumer(data: data))
        var bounds = CGRect(x: 0, y: 0, width: 200, height: 100)
        let context = try #require(CGContext(consumer: consumer, mediaBox: &bounds, nil))
        context.beginPDFPage(nil)
        context.setFillColor(CGColor.white)
        context.fill(bounds)
        let line = NSAttributedString(string: "Secret", attributes: [.font: NSFont.systemFont(ofSize: 12)])
        context.textPosition = CGPoint(x: 30, y: 30)
        CTLineDraw(CTLineCreateWithAttributedString(line), context)
        context.endPDFPage()
        context.closePDF()
        let original = try #require(PDFDocument(data: data as Data))
        #expect(original.string?.contains("Secret") == true)
        let page = try #require(original.page(at: 0))
        let note = PDFAnnotation(bounds: CGRect(x: 50, y: 24, width: 10, height: 10), forType: .text, withProperties: nil)
        note.contents = "Hidden text"
        page.addAnnotation(note)
        try #require(original.dataRepresentation()).write(to: url)
        let document = try await MarkupDocument.open(url, type: .pdf)
        var sheet = MarkupSheet()
        sheet.items = [try #require(MarkupAnnotation(page: 0, points: [a, b], kind: .redact))]
        sheet.rotate(clockwise: true)
        let bytes = try await document.render([0: sheet], jpeg: false)
        let sanitized = try #require(PDFDocument(data: bytes))
        let copy = try #require(sanitized.page(at: 0))
        #expect(copy.annotations.isEmpty)
        #expect(copy.bounds(for: .mediaBox).size == CGSize(width: 100, height: 200))
        #expect((sanitized.string ?? "").isEmpty)
        let dictionary = try #require(copy.pageRef?.dictionary)
        var resources: CGPDFDictionaryRef?, objects: CGPDFDictionaryRef?, fonts: CGPDFDictionaryRef?
        try #require(CGPDFDictionaryGetDictionary(dictionary, "Resources", &resources))
        let res = try #require(resources)
        #expect(!CGPDFDictionaryGetDictionary(res, "Font", &fonts))
        try #require(CGPDFDictionaryGetDictionary(res, "XObject", &objects))
        let xObjects = try #require(objects)
        try #require(CGPDFDictionaryGetCount(xObjects) == 1)
        var stream: CGPDFStreamRef?
        CGPDFDictionaryApplyBlock(xObjects, { _, value, _ in
            CGPDFObjectGetValue(value, .stream, &stream)
        }, nil)
        let embedded = try #require(stream)
        var format = CGPDFDataFormat.raw
        let imageBytes = try #require(CGPDFStreamCopyData(embedded, &format)) as Data
        try #require(format == .raw && imageBytes.count == 300 * 600 * 3)
        // Inspect the embedded image independently of the page's paint order and any overlays.
        for y in 60..<420 {
            let start = (y * 300 + 60) * 3
            #expect(imageBytes[start..<(start + 90 * 3)].allSatisfy { $0 == 0 })
        }
        let preview = copy.thumbnail(of: CGSize(width: 100, height: 200), for: .mediaBox)
        let bitmap = NSBitmapImageRep(cgImage: try #require(preview.cgImage(forProposedRect: nil, context: nil, hints: nil)))
        let pixel = try #require(bitmap.colorAt(x: bitmap.pixelsWide / 3, y: bitmap.pixelsHigh / 3)?.usingColorSpace(.deviceRGB))
        #expect(pixel.redComponent < 0.01)
    }

    @Test func previewControlsRotateAndEditObjectsWithoutTouchingTheSource() async throws {
        let tree = try TestTree(), url = tree.url("input.png")
        let bytes = try MarkupEditorTests.picture()
        try bytes.write(to: url)
        let env = try PreviewEnvironment(tree), browser = BrowserViewController(services: env.services)
        let coordinator = env.services.previews
        defer { coordinator.close() }
        coordinator.show(try #require(FileEntry(url: url)), from: browser, present: false)
        let content = try #require(coordinator.content)
        #expect(content.editor == nil && !content.controls.rotateButton.isHidden && !content.controls.markupButton.isHidden)
        content.controls.rotateButton.performClick(nil)
        let editor = try #require(content.editor)
        await editor.loadingTask?.value
        #expect(editor.canvas.sheet.turns == 3 && editor.toolbar.save.isEnabled)
        editor.undoLast()
        #expect(!editor.toolbar.save.isEnabled && editor.canRedo)
        editor.redoLast()
        #expect(editor.canvas.sheet.turns == 3)
        editor.commit(nil, try #require(MarkupAnnotation(page: 0, text: "Before", at: a)))
        editor.changeText("After")
        editor.duplicateItem()
        #expect(editor.canvas.sheet.items.map(\.text) == ["After", "After"])
        editor.deleteItem()
        editor.undoLast()
        #expect(editor.canvas.sheet.items.count == 2)
        editor.redoLast()
        #expect(editor.canvas.sheet.items.count == 1)
        for width in [720, 1000] {
            content.view.setFrameSize(CGSize(width: width, height: 500))
            content.view.layoutSubtreeIfNeeded()
            #expect(editor.canvas.imageRect.width > 0)
            #expect(editor.toolbar.frame.width <= CGFloat(width))
        }
        content.endEditing()
        #expect(try Data(contentsOf: url) == bytes)
    }

    @Test func dragSelectResizeAndUndoUseTheDisplayedImageAfterRotation() async throws {
        let tree = try TestTree(), url = tree.url("picture.png")
        try MarkupEditorTests.picture().write(to: url)
        let env = try PreviewEnvironment(tree), browser = BrowserViewController(services: env.services)
        let coordinator = env.services.previews
        defer { coordinator.close() }
        coordinator.show(try #require(FileEntry(url: url)), from: browser, present: false)
        let content = try #require(coordinator.content)
        let panel = try #require(coordinator.panel)
        let shortcut = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                                                     timestamp: 0, windowNumber: panel.windowNumber, context: nil,
                                                     characters: "r", charactersIgnoringModifiers: "r", isARepeat: false, keyCode: 15))
        #expect(panel.performKeyEquivalent(with: shortcut))
        let editor = try #require(content.editor)
        await editor.loadingTask?.value
        content.view.layoutSubtreeIfNeeded()
        let canvas = editor.canvas
        try #require(canvas.sheet.turns == 1 && canvas.imageRect.height > canvas.imageRect.width)
        func drag(_ start: CGPoint, _ end: CGPoint) throws {
            func event(_ type: NSEvent.EventType, _ p: CGPoint) throws -> NSEvent {
                let box = canvas.imageRect
                let location = CGPoint(x: box.minX + p.x * box.width, y: box.minY + p.y * box.height)
                return try #require(NSEvent.mouseEvent(with: type, location: canvas.convert(location, to: nil), modifierFlags: [],
                                                        timestamp: 0, windowNumber: panel.windowNumber, context: nil,
                                                        eventNumber: 1, clickCount: 1, pressure: 1))
            }
            canvas.mouseDown(with: try event(.leftMouseDown, start))
            canvas.mouseDragged(with: try event(.leftMouseDragged, end))
            canvas.mouseUp(with: try event(.leftMouseUp, end))
        }
        editor.choose(.arrow)
        try drag(a, b)
        try #require(canvas.sheet.items.count == 1)
        #expect(canvas.sheet.items[0].kind == .arrow)
        try drag(b, CGPoint(x: 0.9, y: 0.8))
        #expect(abs(canvas.sheet.items[0].extent.maxX - 0.9) < 0.001)
        try drag(CGPoint(x: 0.5, y: 0.5), CGPoint(x: 0.55, y: 0.6))
        #expect(abs(canvas.sheet.items[0].extent.minY - 0.3) < 0.001)
        editor.toolbar.undo.performClick(nil)
        #expect(editor.toolbar.redo.isEnabled)
        #expect(abs(canvas.sheet.items[0].extent.minY - 0.2) < 0.001)
        editor.toolbar.redo.performClick(nil)
        #expect(abs(canvas.sheet.items[0].extent.minY - 0.3) < 0.001)
        editor.choose(.text)
        try drag(a, a)
        try #require(canvas.sheet.items.last?.kind == .text)
        editor.toolbar.labelText.stringValue = "Updated"
        editor.toolbar.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification))
        editor.toolbar.bold.performClick(nil)
        #expect(canvas.sheet.items.last?.text == "Updated")
        #expect(canvas.sheet.items.last?.fontName.contains("Bold") == true)
        editor.choose(.ellipse)
        try drag(CGPoint(x: 0.2, y: 0.2), CGPoint(x: 0.4, y: 0.4))
        try #require(canvas.sheet.items.last?.kind == .ellipse)
        #expect(canvas.sheet.items.count == 3)
    }

    @Test func aRotatedImageCanBeSavedAloneAndItsOriginalIsUnchanged() async throws {
        let tree = try TestTree("out/"), url = tree.url("picture.jpg")
        let bytes = try sample(.jpeg)
        try bytes.write(to: url)
        var windows = BrowserWindows.headless
        windows.chooseExportFolder = { _, _, done in done(tree.url("out")); return {} }
        let env = try PreviewEnvironment(tree, windows: windows)
        let browser = BrowserViewController(services: env.services)
        let coordinator = env.services.previews
        defer { coordinator.close() }
        coordinator.show(try #require(FileEntry(url: url)), from: browser, present: false)
        let content = try #require(coordinator.content)
        content.perform(.rotateRight)
        let editor = try #require(content.editor)
        await editor.loadingTask?.value
        editor.saveCopy()
        await editor.savingTask?.value
        try #require(content.editor == nil)
        #expect(try Data(contentsOf: url) == bytes)
        let copy = try await MarkupDocument.open(tree.url("out/picture copy.jpg"), type: .jpeg)
        let image = try await copy.load(0).0
        #expect(image.width == 57 && image.height == 101)
        #expect(env.services.files.history.entries.count == 1)
    }
}
