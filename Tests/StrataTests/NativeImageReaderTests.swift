import AppKit
import CNativeReaders
import CNativeReaderTestSupport
import ImageIO
import StrataDocumentText
import StrataSupport
import Synchronization
import Testing
import UniformTypeIdentifiers
import Vision
@testable import StrataAI
@testable import StrataModel
@testable import StrataPreviews

@MainActor struct NativeImageReaderTests {
    private func image(width: Int = 80, height: Int = 40, type: UTType = .png, orientation: Int = 1, frames: Int = 1,
                       text: String? = nil) throws -> Data {
        let colors = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: colors, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        if let text {
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            (text as NSString).draw(at: CGPoint(x: 20, y: 30), withAttributes: [.font: NSFont.systemFont(ofSize: 46), .foregroundColor: NSColor.black])
            NSGraphicsContext.restoreGraphicsState()
        }
        let bitmap = try #require(context.makeImage())
        let data = NSMutableData()
        let writer = try #require(CGImageDestinationCreateWithData(data, type.identifier as CFString, frames, nil))
        for _ in 0..<frames {
            CGImageDestinationAddImage(writer, bitmap, [
                kCGImagePropertyOrientation: orientation,
                kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2026:05:01 12:34:56", kCGImagePropertyExifOffsetTimeOriginal: "+02:00"],
                kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFModel: "  Test Camera  "],
            ] as CFDictionary)
        }
        #expect(CGImageDestinationFinalize(writer))
        return data as Data
    }

    @Test func nativeImageExceptionsBecomeOrdinaryReadErrors() throws {
        #expect((try #require(STTestImageOpenException()) as NSError).domain == "StrataNativeRead")
        #expect((try #require(STTestImageMetadataException()) as NSError).domain == "StrataNativeRead")
    }

    @Test func imageReadsKeepOrientationCameraDetailsAndSourceBytes() async throws {
        let tree = try TestTree("photo.jpg")
        let data = try image(type: .jpeg, orientation: 6)
        try data.write(to: tree.url("photo.jpg"))
        let metadata = try #require(await ImageFileMetadata.read(tree.url("photo.jpg"), contentType: .jpeg))
        #expect(metadata.width == 80 && metadata.height == 40 && metadata.orientation == 6)
        #expect(metadata.typeIdentifier == "public.jpeg")
        #expect(metadata.captureDate == "2026:05:01 12:34:56")
        #expect(metadata.captureOffset == "+02:00")
        let exif = await PlanItem.exif(tree.url("photo.jpg"), contentType: .jpeg)
        #expect(exif.1 == "Test Camera")
        #expect(exif.0 == ISO8601DateFormatter().date(from: "2026-05-01T10:34:56Z"))
        #expect(await MediaInfo.read(tree.url("photo.jpg"), contentType: .jpeg) == MediaInfo(width: 40, height: 80))
        #expect(try Data(contentsOf: tree.url("photo.jpg")) == data)
        #expect(tree.snapshot() == ["photo.jpg"])
    }

    @Test func decodingOwnsBoundedPixelsAndPreservesRGBColorSpace() throws {
        let data = try image(width: 800, height: 400)
        weak var released: STImageReader?
        let bitmap = try autoreleasepool {
            let reader = try STImageReader.open(data, byteLimit: UInt(data.count), pixelLimit: 320_000, frameLimit: 1)
            released = reader
            return try reader.thumbnail(maximumSide: 100)
        }
        #expect(released == nil)
        #expect(bitmap.image.width == 100 && bitmap.image.height == 50)
        #expect(bitmap.image.colorSpace?.name == CGColorSpace.displayP3)
        #expect(CFDataGetLength(try #require(bitmap.image.dataProvider?.data)) == 100 * 50 * 4)
        let encoded = try bitmap.encoded(jpeg: false, maximumBytes: 100_000)
        let metadata = try STImageReader.metadata(from: encoded, typeHint: nil)
        #expect(metadata.width == 100 && metadata.height == 50 && metadata.typeIdentifier == "public.png")
        let jpeg = try bitmap.encoded(jpeg: true, maximumBytes: 100_000)
        #expect(try STImageReader.metadata(from: jpeg, typeHint: nil).typeIdentifier == "public.jpeg")
        #expect(throws: (any Error).self) { try bitmap.encoded(jpeg: true, maximumBytes: 1) }
    }

    @Test func imageBytePixelAndFrameLimitsAreCheckedBeforeDecoding() throws {
        let data = try image()
        #expect(throws: (any Error).self) { try STImageReader.open(data, byteLimit: UInt(data.count - 1), pixelLimit: 3200, frameLimit: 1) }
        #expect(throws: (any Error).self) { try STImageReader.open(data, byteLimit: UInt(data.count), pixelLimit: 3199, frameLimit: 1) }
        #expect(throws: (any Error).self) { try STImageReader.open(data, byteLimit: UInt(data.count), pixelLimit: 3200, frameLimit: 0) }
        let picture = try PreviewPicture(data)
        #expect(try picture.thumbnail(pixels: 32).width == 32)
        #expect(throws: (any Error).self) { try STImageReader.open(Data(), byteLimit: 100, pixelLimit: 100, frameLimit: 1) }
        #expect(throws: (any Error).self) { try STImageReader.metadata(from: Data("not an image".utf8), typeHint: nil) }
    }

    @Test func animatedImagesRespectTheCallersFrameLimit() throws {
        let first = try STImageReader.open(image(), byteLimit: 1 << 20, pixelLimit: 3200, frameLimit: 1).thumbnail(maximumSide: 80)
        let data = NSMutableData()
        let writer = try #require(CGImageDestinationCreateWithData(data, "com.compuserve.gif" as CFString, 2, nil))
        CGImageDestinationAddImage(writer, first.image, nil)
        CGImageDestinationAddImage(writer, first.image, nil)
        #expect(CGImageDestinationFinalize(writer))
        #expect(throws: (any Error).self) { try STImageReader.open(data as Data, byteLimit: 1 << 20, pixelLimit: 3200, frameLimit: 1) }
        let reader = try STImageReader.open(data as Data, byteLimit: 1 << 20, pixelLimit: 3200, frameLimit: 2)
        #expect(try reader.thumbnail(maximumSide: 40).image.width == 40)
    }

    private func pad(_ url: URL, to size: Int) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.truncate(atOffset: UInt64(size))
    }

    @Test func imageDetailsComeOnlyFromFilesWithinTheLimitWhateverTheyHold() async throws {
        let tree = try TestTree("at-limit.jpg", "over-limit.jpg", "Docker.raw", "empty.png", "cut.jpg")
        let limit = 64 << 10, photo = try image(type: .jpeg)
        for name in ["at-limit.jpg", "over-limit.jpg"] { try photo.write(to: tree.url(name)) }
        try pad(tree.url("at-limit.jpg"), to: limit)
        try pad(tree.url("over-limit.jpg"), to: limit + 1)
        try pad(tree.url("Docker.raw"), to: 8 * limit)
        try photo.prefix(100).write(to: tree.url("cut.jpg"))
        let raw = try #require(UTType(filenameExtension: "raw"))
        #expect(raw.conforms(to: .image))
        let atLimit = await ImageFileMetadata.read(tree.url("at-limit.jpg"), contentType: .jpeg, byteLimit: limit)
        #expect(atLimit?.width == 80 && atLimit?.height == 40)
        // The same photo one byte larger: read at all, it would have its details.
        #expect(await ImageFileMetadata.read(tree.url("over-limit.jpg"), contentType: .jpeg, byteLimit: limit) == nil)
        #expect(await ImageFileMetadata.read(tree.url("Docker.raw"), contentType: raw, byteLimit: limit) == nil)
        #expect(await ImageFileMetadata.read(tree.url("empty.png"), contentType: .png, byteLimit: limit) == nil)
        #expect((await ImageFileMetadata.read(tree.url("cut.jpg"), contentType: .jpeg, byteLimit: limit)?.width ?? 0) == 0)
        #expect(await MediaInfo.read(tree.url("Docker.raw"), contentType: raw) == MediaInfo())
        #expect(await MediaDetails.read(tree.url("Docker.raw"), contentType: raw) == MediaDetails())

        let asked = ReadLog()
        #expect(try await FileSnapshot.read(tree.url("over-limit.jpg"), limit: limit, reader: asked.reader) == nil)
        #expect(asked.count == 0)
        let snapshot = try #require(try await FileSnapshot.read(tree.url("at-limit.jpg"), limit: limit, reader: asked.reader))
        #expect(snapshot.bytes.count == limit && asked.furthest == UInt64(limit))
        #expect(tree.snapshot() == ["Docker.raw", "at-limit.jpg", "cut.jpg", "empty.png", "over-limit.jpg"])
    }

    @Test func imageDetailsRefuseLinksFoldersPipesAndDevices() async throws {
        let tree = try TestTree("photo.png", "link.png -> photo.png", "folder.png/")
        try image().write(to: tree.url("photo.png"))
        let fifo = tree.url("pipe.png")
        #expect(mkfifo(fifo.path, 0o600) == 0)
        for url in [tree.url("link.png"), tree.url("folder.png"), fifo, URL(fileURLWithPath: "/dev/null")] {
            #expect(await ImageFileMetadata.read(url, contentType: .png) == nil, "\(url.path)")
        }
        #expect(await ImageFileMetadata.read(tree.url("photo.png"), contentType: .png)?.width == 80)
        #expect(tree.snapshot() == ["folder.png/", "link.png -> photo.png", "photo.png", "pipe.png"])
    }

    @Test func aFileThatChangesWhileItIsReadGivesNothingAndIsNeverReadPastItsSize() async throws {
        let tree = try TestTree("grown.jpg", "cut.jpg", "replaced.jpg")
        let photo = try image(type: .jpeg)
        let grown = tree.url("grown.jpg"), cut = tree.url("cut.jpg"), replaced = tree.url("replaced.jpg")
        let changes: [(url: URL, change: @Sendable () throws -> Void, reads: Int)] = [
            (grown, {
                let writer = try FileHandle(forWritingTo: grown)
                defer { try? writer.close() }
                try writer.seekToEnd()
                try writer.write(contentsOf: photo)
            }, 1),
            (cut, {
                let writer = try FileHandle(forWritingTo: cut)
                defer { try? writer.close() }
                try writer.truncate(atOffset: UInt64(photo.count / 2))
            }, 2),
            (replaced, { try photo.write(to: replaced, options: .atomic) }, 1),
        ]
        for (url, change, reads) in changes {
            try photo.write(to: url)
            let asked = ReadLog()
            await #expect(throws: (any Error).self, "\(url.lastPathComponent)") {
                try await FileSnapshot.read(url, limit: 1 << 20) { handle, count in
                    if asked.count == 0 { try change() }
                    guard asked.count < 4 else { throw CancellationError() }
                    return try asked.reader(handle, count)
                }
            }
            #expect(asked.furthest <= UInt64(photo.count) && asked.count == reads, "\(url.lastPathComponent)")
        }
        #expect(tree.snapshot() == ["cut.jpg", "grown.jpg", "replaced.jpg"])
    }

    @Test func aReadWhoseRequesterLeavesStopsBeforeItsNextChunk() async throws {
        let tree = try TestTree("scan.tiff")
        let url = tree.url("scan.tiff")
        try Data(count: 3 << 20).write(to: url)
        let asked = ReadLog(), held = DispatchSemaphore(value: 0)
        let (started, start) = AsyncStream<Void>.makeStream()
        let (ended, end) = AsyncStream<Void>.makeStream()
        let read = Task { [ending = Ending(end)] in
            try await FileSnapshot.read(url, limit: 4 << 20) { handle, count in
                withExtendedLifetime(ending) {}
                if asked.count == 0 { start.yield(); held.wait() }
                return try asked.reader(handle, count)
            }
        }
        var starts = started.makeAsyncIterator()
        await starts.next()
        read.cancel()
        await #expect(throws: CancellationError.self) { try await read.value }
        held.signal()
        var ends = ended.makeAsyncIterator()
        await ends.next()
        #expect(asked.count == 1)
        #expect(tree.snapshot() == ["scan.tiff"])
    }

    @Test func bothMediaReadersGiveRealPicturesOfEveryFormatTheirDetails() async throws {
        let tree = try TestTree()
        let pictures: [(name: String, type: UTType, orientation: Int, frames: Int)] = [
            ("photo.jpg", .jpeg, 6, 1), ("photo.png", .png, 6, 1), ("photo.heic", .heic, 6, 1),
            ("pages.tiff", .tiff, 6, 3), ("animation.gif", .gif, 1, 3),
        ]
        for picture in pictures {
            try image(type: picture.type, orientation: picture.orientation, frames: picture.frames).write(to: tree.url(picture.name))
        }
        for picture in pictures {
            let url = tree.url(picture.name), sideways = picture.orientation == 6
            let upright = sideways ? MediaInfo(width: 40, height: 80) : MediaInfo(width: 80, height: 40)
            let metadata = await ImageFileMetadata.read(url, contentType: picture.type)
            #expect(metadata?.width == 80 && metadata?.height == 40 && metadata?.frameCount == picture.frames, "\(picture.name)")
            // A GIF has no orientation to read.
            #expect(metadata?.orientation == (sideways ? 6 : 0), "\(picture.name)")
            #expect(await MediaInfo.read(url, contentType: picture.type) == upright, "\(picture.name)")
            let details = await MediaDetails.read(url, contentType: picture.type)
            #expect(details.basic == upright && details.photo?.frameCount == (picture.frames > 1 ? picture.frames : nil), "\(picture.name)")
        }
        #expect(tree.snapshot() == ["animation.gif", "pages.tiff", "photo.heic", "photo.jpg", "photo.png"])
    }

    @Test func theFilesTypeTellsImageIOWhichCameraFormatItReads() async throws {
        let tree = try TestTree("camera.nef")
        let tiff = try image(width: 640, height: 480, type: .tiff)
        try tiff.write(to: tree.url("camera.nef"))
        let nef = try #require(UTType(filenameExtension: "nef"))
        // Untyped, ImageIO reads a Nikon NEF as the TIFF it is built on, with its small preview's size for its own.
        // A plain TIFF the size of a camera's file shows which of the two ImageIO was told it is.
        #expect(try STImageReader.metadata(from: tiff, typeHint: nil).typeIdentifier == UTType.tiff.identifier)
        #expect(await ImageFileMetadata.read(tree.url("camera.nef"), contentType: nef)?.typeIdentifier == nef.identifier)
        #expect(tree.snapshot() == ["camera.nef"])
    }

    @Test func boundedSnapshotReadsShortChunksWithoutMaterializingAndRefusesEarlyEOF() async throws {
        let tree = try TestTree("file")
        let url = tree.url("file"), bytes = Data("a short file".utf8)
        try bytes.write(to: url)
        let snapshot = try #require(try await FileSnapshot.read(url, limit: bytes.count) { handle, count in
            guard DatalessFile.materializesNothing, !Thread.isMainThread else { throw POSIXError(.EINVAL) }
            return try handle.read(upToCount: min(2, count))
        })
        #expect(snapshot.bytes == bytes && snapshot.source.chosen.url == url)
        let asked = ReadLog()
        await #expect(throws: CocoaError.self) {
            // The first read comes back empty, which must end the snapshot; asked again, it fails another way instead of looping.
            try await FileSnapshot.read(url, limit: bytes.count) { handle, count in
                guard asked.count == 0 else { throw POSIXError(.EIO) }
                _ = try asked.reader(handle, count)
                return Data()
            }
        }
        #expect(try await FileSnapshot.read(url, limit: bytes.count - 1) == nil)
        #expect(try Data(contentsOf: url) == bytes)
        #expect(tree.snapshot() == ["file"])
    }

    @Test func thumbnailRequestsKeepTheirAbsoluteSideLimit() throws {
        let data = try image(width: 5000, height: 1)
        let reader = try STImageReader.open(data, byteLimit: UInt(data.count), pixelLimit: 5000, frameLimit: 1)
        let image = try reader.thumbnail(maximumSide: UInt.max)
        #expect(image.image.width == 4096 && image.image.height == 1)
    }

    @Test func aFailedThumbnailRetiresItsReader() throws {
        let data = try image()
        let reader = try STReaderTestImage.open(data, byteLimit: UInt(data.count), pixelLimit: 3200, frameLimit: 1)
        #expect(throws: (any Error).self) { try reader.thumbnail(maximumSide: 32) }
        #expect(reader.failure != nil)
        #expect(throws: (any Error).self) { try reader.thumbnail(maximumSide: 32) }
        #expect(reader.failure != nil)
        #expect(reader.reads == 1)
    }

    @Test func ordinaryImageTextStillReachesOCR() async throws {
        let tree = try TestTree("text.png")
        let data = try image(width: 800, height: 120, text: "Strata reader check")
        try data.write(to: tree.url("text.png"))
        let text = await TextExtractor.ocrImage(tree.url("text.png"))
        #expect(text?.contains("Strata reader check") == true)
        #expect(try Data(contentsOf: tree.url("text.png")) == data)
        #expect(tree.snapshot() == ["text.png"])
    }

    @Test(.archiveWorkerApp, arguments: [1, 4])
    func scannedPDFTextStillReachesOCRWhenRequested(_ pages: Int) async throws {
        let tree = try TestTree("scan.pdf")
        let bytes = try image(width: 800, height: 120, text: "Strata reader check")
        let source = try #require(CGImageSourceCreateWithData(bytes as CFData, nil))
        let page = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let pdf = NSMutableData()
        let consumer = try #require(CGDataConsumer(data: pdf))
        var rect = CGRect(x: 0, y: 0, width: page.width, height: page.height)
        let context = try #require(CGContext(consumer: consumer, mediaBox: &rect, nil))
        for _ in 0..<pages {
            context.beginPDFPage(nil)
            context.draw(page, in: rect)
            context.endPDFPage()
        }
        context.closePDF()
        try (pdf as Data).write(to: tree.url("scan.pdf"))
        #expect(await TextExtractor.extract(tree.url("scan.pdf")) == nil)
        let text = try #require(await TextExtractor.extract(tree.url("scan.pdf"), options: .init(ocr: true)))
        #expect(text.source == .ocr && text.text.contains("Strata reader check"))
        let recognized = min(pages, PDFTextRequest.ocrPageLimit)
        #expect(text.pageCount == pages && text.pageStarts.count == recognized)
        #expect(text.text.components(separatedBy: "Strata reader check").count == recognized + 1)
        #expect(text.truncated == (pages > recognized))
        let short = try #require(await TextExtractor.extract(tree.url("scan.pdf"), options: .init(maxCharacters: 3, ocr: true)))
        #expect(short.source == .ocr && short.truncated && short.text.utf16.count <= 3)
        #expect(text.text.hasPrefix(short.text))
        #expect(try Data(contentsOf: tree.url("scan.pdf")) == pdf as Data)
        #expect(tree.snapshot() == ["scan.pdf"])
    }

    @Test(arguments: [true, false])
    func OCRFallsBackToFastRecognitionAfterFailureOrEmptyResults(_ throwsError: Bool) async {
        var levels: [RecognizeTextRequest.RecognitionLevel] = []
        let text = await ImageTextRecognition.recognizedText { level in
            levels.append(level)
            if level == .fast { return ["First", "Second"] }
            if throwsError { throw CocoaError(.fileReadUnknown) }
            return []
        }
        #expect(levels == [.accurate, .fast])
        #expect(text == "First\nSecond")
    }

    @Test(arguments: [true, false])
    func OCRDoesNotRetrySuccessOrCancellation(_ cancel: Bool) async {
        var levels: [RecognizeTextRequest.RecognitionLevel] = []
        let text = await ImageTextRecognition.recognizedText { level in
            levels.append(level)
            if cancel { throw CancellationError() }
            return ["Recognized"]
        }
        #expect(levels == [.accurate])
        #expect(text == (cancel ? nil : "Recognized"))
    }

    @Test func cancelledOCRRefusesToStartTheImageRead() async throws {
        let tree = try TestTree("photo.jpg")
        try image(type: .jpeg).write(to: tree.url("photo.jpg"))
        let read = Task { () -> String? in
            withUnsafeCurrentTask { $0?.cancel() }
            return await TextExtractor.ocrImage(tree.url("photo.jpg"))
        }
        #expect(await read.value == nil)
        #expect(await TextExtractor.ocrImage(tree.url("photo.jpg"), maxBytes: 1) == nil)
        #expect(tree.snapshot() == ["photo.jpg"])
    }
}

/// Where each read through a snapshot's reader started and how much it asked for.
private nonisolated final class ReadLog: Sendable {
    private let requests = Mutex<[(start: UInt64, count: Int)]>([])
    var count: Int { requests.withLock { $0.count } }
    var furthest: UInt64 { requests.withLock { $0.map { $0.start + UInt64($0.count) }.max() ?? 0 } }

    var reader: FileRead.Reader {
        { [self] handle, count in
            let start = try handle.offset()
            requests.withLock { $0.append((start, count)) }
            return try handle.read(upToCount: count)
        }
    }
}

/// Says when whatever held it has let go: a read's thread, once its reader is released.
private nonisolated final class Ending: Sendable {
    private let signal: AsyncStream<Void>.Continuation
    init(_ signal: AsyncStream<Void>.Continuation) { self.signal = signal }
    deinit { signal.yield() }
}
