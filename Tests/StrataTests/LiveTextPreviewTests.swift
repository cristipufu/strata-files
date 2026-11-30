import AppKit
import CoreText
import ImageIO
import Testing
import UniformTypeIdentifiers
import VisionKit
@testable import Strata
@testable import StrataModel
@testable import StrataPreviews

@Suite(.archiveWorkerApp)
struct LiveTextPreviewTests {
    private func displayedImage(in preview: LiveTextImagePreview) throws -> NSImageView {
        try #require(preview.contentView.subviews.compactMap { $0 as? NSImageView }.first)
    }

    private func textOverlay(on image: NSImageView) throws -> ImageAnalysisOverlayView {
        try #require(image.subviews.compactMap { $0 as? ImageAnalysisOverlayView }.first)
    }

    private func imageData(type: UTType = .png, frames: Int = 1, orientation: Int = 1) throws -> Data {
        let context = try #require(CGContext(data: nil, width: 640, height: 160, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor.white)
        context.fill(CGRect(x: 0, y: 0, width: 640, height: 160))
        let line = NSAttributedString(string: "Invoice number 7421", attributes: [
            .font: CTFontCreateWithName("Helvetica" as CFString, 44, nil), .foregroundColor: CGColor.black,
        ])
        context.textPosition = CGPoint(x: 32, y: 60)
        CTLineDraw(CTLineCreateWithAttributedString(line), context)
        let image = try #require(context.makeImage())
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, type.identifier as CFString, frames, nil))
        for _ in 0..<frames {
            CGImageDestinationAddImage(destination, image, [kCGImagePropertyOrientation: orientation] as CFDictionary)
        }
        try #require(CGImageDestinationFinalize(destination))
        return data as Data
    }

    @Test func decoderAppliesOrientationAndRejectsMultipleFramesCorruptFilesAndLinks() async throws {
        let tree = try TestTree("corrupt.png", "alias.png -> rotated.jpg", "oversize.png")
        try imageData(type: .jpeg, orientation: 6).write(to: tree.url("rotated.jpg"))
        let image = try await StillImageReader.read(tree.url("rotated.jpg"))
        #expect(image.width == 160 && image.height == 640)
        try imageData(type: .tiff, frames: 2).write(to: tree.url("pages.tiff"))
        try #require(truncate(tree.url("oversize.png").path, 81 << 20) == 0)
        for name in ["pages.tiff", "corrupt.png", "oversize.png"] {
            do {
                _ = try await StillImageReader.read(tree.url(name))
                Issue.record("Expected native Quick Look fallback for \(name)")
            } catch PreviewError.unsupported {}
        }
        await #expect(throws: (any Error).self) { try await StillImageReader.read(tree.url("alias.png")) }
    }

    @Test func closingAnImageCancelsRecognitionAndReleasesTheViewBeforeTheAnalyzerReturns() async throws {
        let tree = try TestTree()
        let url = tree.url("receipt.png")
        try imageData().write(to: url)
        let gate = PreviewReadGate<Void>()
        var preview: LiveTextImagePreview? = LiveTextImagePreview(url: url, fallback: { Issue.record("Unexpected fallback") }) { _ in
            try await gate.read()
            throw CocoaError(.userCancelled)
        }
        await preview?.loadingTask?.value
        let task = try #require(preview?.recognition)
        await gate.waitUntilStarted()
        let imageView = try displayedImage(in: #require(preview))
        #expect(imageView.image != nil)
        preview?.stop()
        #expect(task.isCancelled && imageView.image == nil)
        weak let released = preview
        preview = nil
        #expect(released == nil)
        gate.finish(.success(()))
        await task.value
        #expect(imageView.image == nil)
    }

    @Test(.enabled(if: ImageAnalyzer.isSupported)) func aLateSuccessfulAnalysisCannotRepopulateAStoppedPreview() async throws {
        let tree = try TestTree()
        let url = tree.url("receipt.png")
        try imageData().write(to: url)
        let image = try await StillImageReader.read(url)
        let analysis = try await ImageAnalyzer().analyze(image, orientation: .up, configuration: .init(.text))
        try #require(analysis.hasResults(for: .text))
        let gate = PreviewReadGate<Void>()
        let preview = LiveTextImagePreview(url: url, fallback: { Issue.record("Unexpected fallback") }) { _ in
            try await gate.read()
            return analysis
        }
        await preview.loadingTask?.value
        let task = try #require(preview.recognition)
        await gate.waitUntilStarted()
        preview.stop()
        gate.finish(.success(()))
        await task.value
        let imageView = try displayedImage(in: preview)
        let overlay = try textOverlay(on: imageView)
        #expect(imageView.image == nil && overlay.analysis == nil)
    }

    @Test(.enabled(if: ImageAnalyzer.isSupported)) func nativeFallbackRefusesAnImageThatBecameAPlaceholder() async throws {
        let tree = try TestTree("remote/receipt.png")
        let url = tree.url("remote/receipt.png")
        let provider = PreviewTestProvider(root: tree.url("remote"), files: ["receipt.png": Data("broken image".utf8)])
        try await provider.fetch([url])
        let environment = try PreviewEnvironment(tree, providers: [provider])
        let browser = BrowserViewController(services: environment.services)
        let coordinator = environment.services.previews
        defer { coordinator.close() }
        coordinator.show(try #require(FileEntry(url: url)), from: browser, present: false)
        let file = try #require(coordinator.content?.fileView)
        let photo = try #require(file.subviews.compactMap { $0 as? LiveTextImagePreview }.first)
        provider.markPlaceholder(url)
        await photo.loadingTask?.value
        #expect(file.shownURL == nil && photo.superview == nil)
        #expect(provider.fetched == [url])
        #expect(coordinator.panel?.isVisible == false)
    }

    @Test func analysisFailureKeepsTheImageAndUnsupportedDecodingUsesFallback() async throws {
        let tree = try TestTree("broken.png")
        let url = tree.url("receipt.png")
        try imageData().write(to: url)
        var fallbacks = 0
        let preview = LiveTextImagePreview(url: url, fallback: { fallbacks += 1 }) { _ in throw CocoaError(.fileReadUnknown) }
        await preview.loadingTask?.value
        await preview.recognition?.value
        let image = try displayedImage(in: preview)
        let overlay = try textOverlay(on: image)
        #expect(image.image != nil && overlay.analysis == nil && fallbacks == 0)
        let broken = LiveTextImagePreview(url: tree.url("broken.png"), fallback: { fallbacks += 1 }) { _ in
            Issue.record("Recognition ran on an undecodable image")
            throw CocoaError(.fileReadCorruptFile)
        }
        await broken.loadingTask?.value
        #expect(fallbacks == 1 && broken.recognition == nil)
    }

    @Test(.enabled(if: ImageAnalyzer.isSupported)) func localAndArchivedImagesRecognizeAndCopySelectedText() async throws {
        let tree = try TestTree()
        let bytes = try imageData()
        try bytes.write(to: tree.url("receipt.png"))
        try StoredZIP.make([("receipt.png", bytes)]).write(to: tree.url("receipts.zip"))
        let environment = try PreviewEnvironment(tree)
        let browser = BrowserViewController(services: environment.services)
        _ = browser.view
        let coordinator = environment.services.previews
        defer { coordinator.close() }
        for name in ["receipt.png", "receipts.zip"] {
            coordinator.show(try #require(FileEntry(url: tree.url(name))), from: browser, present: false)
            let panel = try #require(coordinator.panel)
            let content = try #require(coordinator.content)
            #expect(!panel.isVisible)
            if content.session.isContainer {
                await content.session.task?.value
                let receipt = try #require(content.session.roots.first { $0.name == "receipt.png" })
                content.session.select(receipt)
                await content.archiveContent.task?.value
            }
            let photo = try #require(content.fileView.subviews.compactMap { $0 as? LiveTextImagePreview }.first)
            await photo.loadingTask?.value
            await photo.recognition?.value
            panel.contentView?.layoutSubtreeIfNeeded()
            let image = try displayedImage(in: photo)
            let overlay = try textOverlay(on: image)
            #expect(overlay.trackingImageView === image && image.bounds == overlay.frame)
            let range = try #require(overlay.text.range(of: "7421"))
            overlay.selectedRanges = [range]
            try #require(panel.makeFirstResponder(overlay))
            try #require(photo.selectedText == "7421")
            let arrow = String(try #require(UnicodeScalar(NSDownArrowFunctionKey)))
            let down = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: panel.windowNumber, context: nil, characters: arrow, charactersIgnoringModifiers: arrow,
                isARepeat: false, keyCode: KeyCode.downArrow))
            #expect(!coordinator.handleNavigationKey(down))
            content.copy(nil)
            #expect(environment.pasteboard.string(forType: .string) == "7421")
            #expect(!environment.services.clipboard.hasFiles)
            panel.makeFirstResponder(nil)
            #expect(!content.fileView.hasSelectedImageText)
            content.copy(nil)
            await content.archiveContent.commandTask?.value
            #expect(environment.services.clipboard.read().urls.first?.lastPathComponent == "receipt.png")
            #expect(!panel.isVisible)
        }
    }
}
