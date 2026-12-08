import AppKit
import CoreML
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
        try #require(preview.viewport.documentView as? NSImageView)
    }

    private func imageData(type: UTType = .png, frames: Int = 1, orientation: Int = 1, width: Int = 640) throws -> Data {
        let context = try #require(CGContext(data: nil, width: width, height: 160, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor.white)
        context.fill(CGRect(x: 0, y: 0, width: width, height: 160))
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

    @Test func zoomKeepsOriginalPixelsAndTheOverlayAlignedWhilePanningAndRefitting() async throws {
        let tree = try TestTree()
        let url = tree.url("wide.png")
        try imageData(width: 6200).write(to: url)
        let document = try await StillImageReader.read(url)
        #expect(document.overview.width == 4096 && document.pixelSize.width == 6200)
        let environment = try PreviewEnvironment(tree)
        let browser = BrowserViewController(services: environment.services)
        let coordinator = environment.services.previews
        coordinator.show(try #require(FileEntry(url: url)), from: browser, present: false)
        defer { coordinator.close() }
        let content = try #require(coordinator.content)
        let photo = try #require(content.fileView.imagePreview)
        let viewport = photo.viewport
        let panel = try #require(coordinator.panel)
        panel.contentView?.layoutSubtreeIfNeeded()
        await photo.loadingTask?.value
        panel.contentView?.layoutSubtreeIfNeeded()
        let fitted = viewport.magnification
        #expect(fitted > 0 && fitted < 1 && viewport.fitsWindow)
        content.biggerIcons(nil)
        #expect(viewport.magnification > fitted && !viewport.fitsWindow)
        content.smallerIcons(nil)
        #expect(abs(viewport.magnification - fitted) < 0.001)
        await photo.recognition?.value
        viewport.actualSize()
        await photo.detailRequest?.value
        let image = viewport.imageView
        let overlay = photo.overlay
        let original = try #require(image.image?.cgImage(forProposedRect: nil, context: nil, hints: nil))
        #expect(original.width == 6200)
        #expect(viewport.magnification * viewport.screenScale == 1)
        let clip = viewport.contentView
        clip.scroll(to: NSPoint(x: 3000, y: clip.bounds.minY))
        viewport.reflectScrolledClipView(clip)
        #expect(viewport.documentVisibleRect.minX > 0)
        #expect(overlay.frame == viewport.bounds)
        #expect(photo.contentsRect(for: overlay).minX < 0)
        if ImageAnalyzer.isSupported {
            #expect(!overlay.analysisHasText(at: CGPoint(x: 56, y: overlay.bounds.midY)))
        }
        viewport.fit()
        #expect(viewport.fitsWindow && abs(viewport.magnification - fitted) < 0.001)
        #expect(!panel.isVisible)
    }

    @Test func decoderAppliesOrientationAndRejectsMultipleFramesCorruptFilesAndLinks() async throws {
        let tree = try TestTree("corrupt.png", "alias.png -> rotated.jpg", "oversize.png")
        try imageData(type: .jpeg, orientation: 6).write(to: tree.url("rotated.jpg"))
        let image = try await StillImageReader.read(tree.url("rotated.jpg")).overview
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
        let image = try await StillImageReader.read(url).overview
        let analysis = try await ImageAnalyzer().analyze(image, orientation: .up, configuration: .init(.text))
        let active = LiveTextImagePreview(url: url, fallback: nil) { _ in analysis }
        await active.loadingTask?.value
        await active.recognition?.value
        #expect(active.overlay.analysis === analysis)
        active.stop()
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
        let overlay = preview.overlay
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
        let overlay = preview.overlay
        #expect(image.image != nil && overlay.analysis == nil && fallbacks == 0)
        let broken = LiveTextImagePreview(url: tree.url("broken.png"), fallback: { fallbacks += 1 }) { _ in
            Issue.record("Recognition ran on an undecodable image")
            throw CocoaError(.fileReadCorruptFile)
        }
        await broken.loadingTask?.value
        #expect(fallbacks == 1 && broken.recognition == nil)
    }

    private func systemRecognizesReceipt(_ data: Data) async throws -> Bool {
        // macOS 27's Live Text can return no text in a VM without a Neural Engine.
        // Compare with VisionKit directly there. The macOS 26 CI job requires the full selection path.
        if #available(macOS 27, *), !MLComputeDevice.allComputeDevices.contains(where: {
            if case .neuralEngine = $0 { return true }
            return false
        }) {
            let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
            let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
            let analysis = try await ImageAnalyzer().analyze(image, orientation: .up, configuration: .init(.text))
            return analysis.hasResults(for: .text)
        }
        return true
    }

    @Test(.enabled(if: ImageAnalyzer.isSupported)) func localAndArchivedImagesRecognizeAndCopySelectedText() async throws {
        let tree = try TestTree()
        let bytes = try imageData()
        let systemRecognizesText = try await systemRecognizesReceipt(bytes)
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
            let overlay = photo.overlay
            #expect(overlay.frame == photo.viewport.bounds)
            #expect(overlay.contentsRect.width > 0)
            if systemRecognizesText {
                let glyph = NSPoint(x: 56, y: 78)
                let image = photo.viewport.imageView
                #expect(overlay.analysisHasText(at: overlay.convert(glyph, from: image)))
                photo.zoom(larger: true)
                #expect(overlay.analysisHasText(at: overlay.convert(glyph, from: image)))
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
            } else {
                #expect(photo.viewport.imageView.image != nil)
                #expect(overlay.analysis == nil && photo.selectedText == nil)
            }
            #expect(!content.fileView.hasSelectedImageText)
            content.copy(nil)
            await content.archiveContent.commandTask?.value
            #expect(environment.services.clipboard.read().urls.first?.lastPathComponent == "receipt.png")
            #expect(!panel.isVisible)
        }
    }
}
