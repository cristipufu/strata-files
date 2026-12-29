import Foundation
import AppKit
import AVKit
import Testing
import StrataMediaProtocol
import StrataMediaSource
import StrataPreviews
import os
@testable import Strata
@testable import StrataArchives
@testable import StrataArchiveClient
@testable import StrataModel

@Suite(.archiveWorkerApp) struct MediaAnalysisTests {
    @Test func realSandboxedWorkerGeneratesBoundedRawFramesFromPinnedDescriptor() async throws {
        let tree = try TestTree("video.mov")
        let movie = try #require(Data(base64Encoded: MediaFixtures.movie, options: .ignoreUnknownCharacters))
        try movie.write(to: tree.url("video.mov"))
        let source = try FileReadSource(tree.url("video.mov"))
        let request = try MediaAnalysisRequest()
        let reply = try await source.read { file in
            try await ReadWorker.send(.init(request.encoded), file: file, timeout: 20,
                outputLimit: MediaFrames.outputLimit, worker: .media)
        }
        #expect(reply.1 == .success, "\(String(decoding: reply.0, as: UTF8.self))")
        let frames = try MediaFrames(encoded: reply.0)
        #expect(frames.frames.count == MediaFrames.frameLimit)
        #expect(frames.frames.allSatisfy { $0.width == 64 && $0.height == 48 && $0.rgba.count == 64 * 48 * 4 })
        #expect(try Data(contentsOf: tree.url("video.mov")) == movie)
    }

    @Test func aLocalAssetCannotOpenExternalMediaOrExceedItsReadAllowance() async throws {
        let tree = try TestTree("video.mov")
        let movie = try #require(Data(base64Encoded: MediaFixtures.movie, options: .ignoreUnknownCharacters))
        let url = tree.url("video.mov")
        try movie.write(to: url)
        let source = try FileReadSource(url)
        let results = try await source.read(allowingMaterialization: false) { file in
            var details: [MediaInfo] = []
            for limit: Int64 in [0, 1 << 20] {
                let info = try await PinnedMediaResource.read(descriptor: file.fileDescriptor, length: source.size,
                                                             type: "com.apple.quicktime-movie", byteLimit: limit) { asset in
                    #expect(!asset.url.isFileURL && asset.referenceRestrictions == .forbidAll)
                    return await MediaInfo.readAsset(asset)
                }
                details.append(info)
            }
            return details
        }
        #expect(results.first == MediaInfo())
        #expect(results.last?.dimensions == "64 × 48")
        #expect(try Data(contentsOf: url) == movie)
    }

    @Test func malformedWorkerFramesAreRejectedBeforePixelAllocation() throws {
        for bytes in [Data(), Data([1]), Data(repeating: 255, count: 40), Data(repeating: 0, count: 40)] {
            #expect(throws: (any Error).self) { try MediaFrames(encoded: bytes) }
        }
        let pixel = try MediaFrame(requested: 0, actual: 0, width: 1, height: 1, rgba: Data(repeating: 255, count: 4))
        let valid = try MediaFrames(duration: 1, frames: [pixel]).encoded
        #expect(try MediaFrames(encoded: valid).frames.count == 1)
        #expect(throws: (any Error).self) { try MediaFrames(encoded: valid.dropLast()) }
        #expect(throws: (any Error).self) { try MediaFrames(encoded: valid + Data([0])) }
        #expect(throws: (any Error).self) { try MediaAnalysisRequest(operation: .frame(.nan)) }
        #expect(throws: (any Error).self) { try MediaAnalysisRequest(operation: .frame(-.infinity)) }
        #expect(throws: (any Error).self) { try MediaAnalysisRequest(typeIdentifier: "../file") }
        for offset in valid.indices {
            #expect(throws: (any Error).self) { try MediaFrames(encoded: valid.prefix(offset)) }
        }
    }

    @Test func mediaWorkersRefuseInvalidFilesAndRespectLoweredMemoryLimits() async throws {
        let tree = try TestTree("video.mov", "bad.mov")
        try #require(Data(base64Encoded: MediaFixtures.movie, options: .ignoreUnknownCharacters)).write(to: tree.url("video.mov"))
        let request = try MediaAnalysisRequest().encoded
        let source = try FileReadSource(tree.url("video.mov"))
        let limited = try await source.read { file in
            try await ReadWorker.send(.init(request), file: file, timeout: 20, worker: .media, limits: .init(memory: 1))
        }
        #expect(limited.1 == .limit)
        let bad = try FileReadSource(tree.url("bad.mov"))
        let invalid = try await bad.read { file in try await ReadWorker.send(.init(request), file: file, timeout: 20, worker: .media) }
        #expect(invalid.1 == .unreadable && invalid.0.isEmpty)
    }
}

@MainActor struct MediaFrameSessionTests {
    @Test func malformedChapterTimesNeverReachTheNativePlayer() throws {
        for time in [Double.nan, .infinity, -.infinity, -1, .greatestFiniteMagnitude, 11] {
            #expect(MediaPreviewView.seekTime(time, duration: 10) == nil)
        }
        for duration in [Double.nan, .infinity, 0, -1, .greatestFiniteMagnitude] {
            #expect(MediaPreviewView.seekTime(0, duration: duration) == nil)
        }
        let start = try #require(MediaPreviewView.seekTime(0, duration: 10))
        let end = try #require(MediaPreviewView.seekTime(10, duration: 10))
        #expect(start.isNumeric && start.seconds == 0 && end.isNumeric && end.seconds == 10)
    }

    @Test func nativeStoryboardDrawingFitsTheImageAndLeavesLetterboxingClear() throws {
        let frame = try MediaFrame(requested: 0, actual: 0, width: 2, height: 1, rgba: Data([255, 0, 0, 255, 255, 0, 0, 255]))
        let view = MediaStoryboardView(frame: NSRect(x: 0, y: 0, width: 24, height: 64))
        view.show(try MediaFrames(duration: 1, frames: [frame]))
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 24, pixelsHigh: 64,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        let context = try #require(NSGraphicsContext(bitmapImageRep: bitmap))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = context
        NSColor.clear.setFill(); view.bounds.fill(using: .copy)
        view.draw(view.bounds)
        #expect(try #require(bitmap.colorAt(x: 12, y: 32)).redComponent > 0.9)
        #expect(try #require(bitmap.colorAt(x: 12, y: 1)).alphaComponent < 0.01)
        view.frame.size.width = 1
        view.draw(view.bounds)
    }

    @Test func sourceFileDetectionWinsOverAmbiguousSystemMediaTypes() {
        guard case .code = PreviewFormat(url: URL(fileURLWithPath: "/fixture/source.ts"), contentType: .mpeg2TransportStream) else {
            Issue.record("TypeScript must keep its source preview"); return
        }
        guard case .video = PreviewFormat(url: URL(fileURLWithPath: "/fixture/video.mp4"), contentType: .mpeg4Movie) else {
            Issue.record("Movies must get their media preview"); return
        }
        guard case .audio = PreviewFormat(url: URL(fileURLWithPath: "/fixture/audio.wav"), contentType: .wav) else {
            Issue.record("Audio must get its waveform preview"); return
        }
    }

    @Test func autoplayUsesThePreviewWindowsPreferenceAndStopsThePreviousSilentMovie() async throws {
        let tree = try TestTree("first.mov", "second.mov")
        let movie = try #require(Data(base64Encoded: MediaFixtures.movie, options: .ignoreUnknownCharacters))
        for name in ["first.mov", "second.mov"] { try movie.write(to: tree.url(name)) }
        let environment = try PreviewEnvironment(tree)
        let browser = BrowserViewController(services: environment.services)
        let coordinator = environment.services.previews
        defer { coordinator.close() }

        func preview(_ name: String) async throws -> AVPlayer {
            coordinator.show(try #require(FileEntry(url: tree.url(name))), from: browser, present: false)
            let file = try #require(coordinator.content?.fileView)
            let media = try #require(file.subviews.compactMap { $0 as? MediaPreviewView }.first)
            await media.loadingTask?.value
            let native = try #require(media.contentView.subviews.compactMap { $0 as? AVPlayerView }.first)
            return try #require(native.player)
        }
        #expect(!environment.preferences.autoplayVideoPreviews)
        let paused = try await preview("first.mov")
        #expect(paused.rate == 0)
        environment.preferences.autoplayVideoPreviews = true
        let inspector = try #require(RichPreview.makeView(for: tree.url("first.mov"), contentType: .quickTimeMovie,
            preferences: environment.preferences, clipboard: environment.services.clipboard) as? MediaPreviewView)
        let hidden = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 240), styleMask: [.titled],
                              backing: .buffered, defer: true)
        hidden.isReleasedWhenClosed = false
        hidden.contentView = inspector
        defer { inspector.stop(); hidden.contentView = nil; hidden.close() }
        await inspector.loadingTask?.value
        let inspectorVideo = try #require(inspector.contentView.subviews.compactMap { $0 as? AVPlayerView }.first)
        let inspectorPlayer = try #require(inspectorVideo.player)
        #expect(inspectorPlayer.rate == 0 && !hidden.isVisible)
        let first = try await preview("second.mov")
        #expect(first.rate > 0)
        #expect(try await stopped(paused))
        let second = try await preview("first.mov")
        #expect(second.rate > 0)
        #expect(try await stopped(first))
        second.pause()
        #expect(second.rate == 0 && coordinator.panel?.isVisible == false)
        coordinator.close()
        #expect(try await stopped(second))
    }

    @Test func audioAutoplayIsOptInForStrataQuickLookAndStopsWhenReplacedOrClosed() async throws {
        let tree = try TestTree("first.wav", "second.wav", "video.mov")
        let wave = MediaFixtures.wave()
        for name in ["first.wav", "second.wav"] { try wave.write(to: tree.url(name)) }
        try #require(Data(base64Encoded: MediaFixtures.movie, options: .ignoreUnknownCharacters)).write(to: tree.url("video.mov"))
        let environment = try PreviewEnvironment(tree)
        let browser = BrowserViewController(services: environment.services)
        let coordinator = environment.services.previews
        let preferences = environment.preferences
        defer { coordinator.close() }

        func show(_ name: String) throws -> MediaPreviewView {
            coordinator.show(try #require(FileEntry(url: tree.url(name))), from: browser, present: false)
            let file = try #require(coordinator.content?.fileView)
            return try #require(file.subviews.compactMap { $0 as? MediaPreviewView }.first)
        }
        func nativePlayer(in media: MediaPreviewView) throws -> AVPlayerView {
            try #require(media.contentView.subviews.compactMap { $0 as? AVPlayerView }.first)
        }
        func loadPlayer(in media: MediaPreviewView) async throws -> AVPlayer {
            await media.loadingTask?.value
            return try #require(nativePlayer(in: media).player)
        }

        #expect(!preferences.autoplayAudioPreviews)
        let paused = try await loadPlayer(in: show("first.wav"))
        #expect(paused.rate == 0)
        preferences.autoplayVideoPreviews = true
        let onlyVideoEnabled = try await loadPlayer(in: show("second.wav"))
        #expect(onlyVideoEnabled.rate == 0)
        preferences.autoplayVideoPreviews = false
        preferences.autoplayAudioPreviews = true

        var pending: DispatchWorkItem?
        let inspector = InspectorViewController(services: environment.services, previewScheduler: { pending = $0 })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 700),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = inspector
        defer { window.close(); window.contentViewController = nil }
        let entry = try #require(FileEntry(url: tree.url("first.wav")))
        inspector.show(entries: [entry], folder: nil, folderSize: { _ in nil }, canMeasure: { _ in false })
        try #require(pending).perform()
        pending = nil
        await inspector.previewAvailability.task?.value
        let inspectorMedia = try #require(inspector.richPreview as? MediaPreviewView)
        let inspectorPlayer = try await loadPlayer(in: inspectorMedia)
        #expect(inspectorPlayer.rate == 0 && !window.isVisible)

        let playing = try await loadPlayer(in: show("first.wav"))
        #expect(playing.rate > 0)
        let video = try await loadPlayer(in: show("video.mov"))
        #expect(video.rate == 0 && coordinator.panel?.isVisible == false)
        #expect(try await stopped(playing))
        let closing = try await loadPlayer(in: show("second.wav"))
        #expect(closing.rate > 0)
        coordinator.close()
        #expect(try await stopped(closing))

        let background = try show("first.wav")
        let activePlayer = try await loadPlayer(in: background)
        #expect(activePlayer.rate > 0)
        background.pauseAutoplay()
        #expect(activePlayer.rate == 0)
        let hiddenWhileLoading = try show("second.wav")
        hiddenWhileLoading.pauseAutoplay()
        let hiddenPlayer = try await loadPlayer(in: hiddenWhileLoading)
        #expect(hiddenPlayer.rate == 0)
        hiddenWhileLoading.togglePlay()
        #expect(hiddenPlayer.rate > 0)

        let removed = try show("first.wav")
        let load = try #require(removed.loadingTask)
        let removedPlayer = try nativePlayer(in: removed)
        _ = try show("second.wav")
        await load.value
        #expect(removed.loadingTask == nil && removedPlayer.player == nil)
        let cancelled = try show("first.wav")
        let pendingLoad = try #require(cancelled.loadingTask)
        let cancelledPlayer = try nativePlayer(in: cancelled)
        coordinator.close()
        await pendingLoad.value
        #expect(cancelled.loadingTask == nil && cancelledPlayer.player == nil)
        #expect(try Data(contentsOf: tree.url("first.wav")) == wave)
    }

    // AVPlayer lets go of its item a moment after it is asked to, so a stopped player is waited for.
    private func stopped(_ player: AVPlayer) async throws -> Bool {
        func isStopped() -> Bool { player.currentItem == nil && player.rate == 0 }
        for _ in 0..<500 where !isStopped() { try await Task.sleep(for: .milliseconds(10)) }
        return isStopped()
    }

    @Test func nativePlayerDefaultsToPausedAndReleasesItsItemWhenTheWindowCloses() async throws {
        let tree = try TestTree("video.mov")
        try #require(Data(base64Encoded: MediaFixtures.movie, options: .ignoreUnknownCharacters)).write(to: tree.url("video.mov"))
        let reader = MediaAnalysisReader(read: { _, _ in
            let frame = try MediaFrame(requested: 0, actual: 0, width: 1, height: 1, rgba: Data(repeating: 0, count: 4))
            return try MediaFrames(duration: 1, frames: [frame])
        })
        let view = MediaPreviewView(url: tree.url("video.mov"), type: .quickTimeMovie, reader: reader)
        #expect(view.loadingTask == nil)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 230, height: 340), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        await view.loadingTask?.value
        view.layoutSubtreeIfNeeded()
        let native = try #require(view.contentView.subviews.compactMap { $0 as? AVPlayerView }.first)
        #expect(native.controlsStyle == .none && !native.isHidden && view.fittingSize.width < 240)
        #expect(native.player != nil && native.player?.rate == 0)
        #expect(view.scrubber.isEnabled && view.scrubber.maxValue == view.duration && view.duration > 0)
        #expect(view.scrubber.frame.width > 120 && view.scrubber.frame.height == 24)
        for timeline in [view.scrubber, view.storyboardView, view.waveformView] as [MediaTimelineView] {
            #expect(timeline.acceptsFirstMouse(for: nil) && !timeline.mouseDownCanMoveWindow)
        }
        view.seek(view.duration / 2)
        view.layoutSubtreeIfNeeded()
        #expect(view.scrubber.frame.width > 120)
        #expect(abs(view.playhead - view.duration / 2) < 0.01)
        #expect(abs(view.scrubber.doubleValue - view.duration / 2) < 0.01)
        #expect(abs(view.storyboardView.playhead - view.duration / 2) < 0.01)
        view.toggleMute()
        #expect(native.player?.isMuted == true)
        view.toggleMute()
        #expect(native.player?.isMuted == false)
        let center = native.convert(NSPoint(x: native.bounds.midX, y: native.bounds.midY), to: view.contentView)
        #expect(native.hitTest(center) === native && native.acceptsFirstMouse(for: nil) && !native.mouseDownCanMoveWindow)
        let click = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: native.convert(NSPoint(x: native.bounds.midX, y: native.bounds.midY), to: nil),
            modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        native.mouseDown(with: click)
        #expect(view.playButton.image?.accessibilityDescription == "Pause")
        native.mouseDown(with: click)
        #expect(view.playButton.image?.accessibilityDescription == "Play")
        window.close()
        #expect(native.player == nil && view.loadingTask == nil && view.playhead == 0 && view.storyboardView.playhead == 0)
    }

    @Test func audioPreviewHidesVideoSurfaceAndAllowsFullDurationScrubbingWithoutWaveform() async throws {
        let tree = try TestTree("sound.wav")
        try MediaFixtures.wave().write(to: tree.url("sound.wav"))
        let reader = MediaAnalysisReader(waveformRead: { _, _ in throw MediaAnalysisFailure.unsupported })
        let view = MediaPreviewView(url: tree.url("sound.wav"), type: .wav, reader: reader)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 280), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        await view.loadingTask?.value
        let native = try #require(view.contentView.subviews.compactMap { $0 as? AVPlayerView }.first)
        #expect(native.isHidden && view.fittingSize.width < 240)
        #expect(view.scrubber.isEnabled && abs(view.duration - 1) < 0.05)
        view.layoutSubtreeIfNeeded()
        let midpoint = view.scrubber.convert(NSPoint(x: view.scrubber.bounds.midX, y: view.scrubber.bounds.maxY - 2), to: nil)
        let quarter = view.scrubber.convert(NSPoint(x: view.scrubber.trackRect.minX + view.scrubber.trackRect.width * 0.25, y: 2), to: nil)
        let clickDown = try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: midpoint, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        let dragEvent = try #require(NSEvent.mouseEvent(with: .leftMouseDragged, location: quarter, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        let clickUp = try #require(NSEvent.mouseEvent(with: .leftMouseUp, location: quarter, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 0))
        view.scrubber.mouseDown(with: clickDown)
        #expect(view.scrubber.isTracking && !view.scrubber.isDragging && abs(view.playhead - view.duration * 0.5) < 0.05)
        view.scrubber.mouseDragged(with: dragEvent)
        #expect(view.scrubber.isTracking && view.scrubber.isDragging && abs(view.playhead - view.duration * 0.25) < 0.05)
        view.scrubber.mouseUp(with: clickUp)
        #expect(!view.scrubber.isTracking && !view.scrubber.isDragging && abs(view.playhead - view.duration * 0.25) < 0.05)
        view.scrubber.mouseDown(with: clickDown)
        #expect(view.scrubber.isTracking)
        view.scrubber.isHidden = true
        #expect(!view.scrubber.isTracking && !view.scrubber.isDragging)
        view.scrubber.isHidden = false
        view.seek(0.75)
        #expect(abs(view.playhead - 0.75) < 0.01 && abs(view.scrubber.doubleValue - 0.75) < 0.01)
        #expect(abs(view.waveformView.playhead - 0.75) < 0.01)
        window.close()
        #expect(native.player == nil && view.playhead == 0 && view.waveformView.playhead == 0)
    }

    @Test func replacingAndClosingASelectionRejectsLateFrames() async throws {
        let tree = try TestTree("a.mov", "b.mov")
        let first = try FileReadSource(tree.url("a.mov")), second = try FileReadSource(tree.url("b.mov"))
        let held = HeldFrames()
        var started = held.started.makeAsyncIterator()
        let session = MediaFrameSession(reader: MediaAnalysisReader(read: { source, _ in await held.read(source.chosen.url) }))
        session.show(first, type: "public.movie")
        #expect(await started.next() == first.chosen.url)
        let old = try #require(session.task)
        session.show(second, type: "public.movie")
        #expect(await started.next() == second.chosen.url)
        let current = try #require(session.task)
        try await held.finish(1, duration: 2)
        await current.value
        #expect(session.frames?.duration == 2)
        try await held.finish(0, duration: 1)
        await old.value
        #expect(session.frames?.duration == 2)
        session.show(first, type: "public.movie")
        #expect(await started.next() == first.chosen.url)
        let closing = try #require(session.task)
        session.stop()
        try await held.finish(2, duration: 3)
        await closing.value
        #expect(session.frames == nil && session.task == nil)
    }

    @Test func pendingFramesDoNotRetainTheirPresentation() async throws {
        let tree = try TestTree("a.mov"), held = HeldFrames()
        var started = held.started.makeAsyncIterator()
        var session: MediaFrameSession? = MediaFrameSession(reader: MediaAnalysisReader(read: { source, _ in await held.read(source.chosen.url) }))
        let source = try FileReadSource(tree.url("a.mov"))
        session?.show(source, type: "public.movie")
        #expect(await started.next() == source.chosen.url)
        let task = try #require(session?.task)
        weak var released = session
        session = nil
        #expect(released == nil)
        try await held.finish(0, duration: 1)
        await task.value
    }
}

private actor HeldFrames {
    nonisolated let started: AsyncStream<URL>
    private let signal: AsyncStream<URL>.Continuation
    private var reads: [CheckedContinuation<MediaFrames, Never>] = []
    init() { (started, signal) = AsyncStream.makeStream() }
    func read(_ url: URL) async -> MediaFrames {
        await withCheckedContinuation { reads.append($0); signal.yield(url) }
    }
    func finish(_ index: Int, duration: Double) throws {
        let frame = try MediaFrame(requested: 0, actual: 0, width: 1, height: 1, rgba: Data(repeating: 0, count: 4))
        reads[index].resume(returning: try MediaFrames(duration: duration, frames: [frame]))
    }
}
