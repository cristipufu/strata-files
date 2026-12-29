import AVKit
import AppKit
import StrataPreviews
import Testing
@testable import Strata
@testable import StrataFiles
@testable import StrataModel

@MainActor struct AudioAutoplayLifecycleTests {
    @Test(arguments: [true, false])
    func deactivationCancelsAudioBeforeOrAfterProviderDownload(beforeDownload: Bool) async throws {
        let tree = try TestTree("copy/delayed.wav", "next.wav")
        let wave = MediaFixtures.wave()
        let gate = PreviewReadGate<Void>()
        let provider = PreviewTestProvider(root: tree.url("copy"), files: ["delayed.wav": wave], gates: ["delayed.wav": gate])
        let environment = try PreviewEnvironment(tree, providers: [provider])
        let browser = BrowserViewController(services: environment.services)
        let preview = environment.services.previews
        defer { preview.close(); gate.finish(.failure(CancellationError())); browser.stopBackgroundWork() }
        environment.preferences.autoplayAudioPreviews = true
        preview.show(try #require(FileEntry(url: tree.url("copy/delayed.wav"))), from: browser, present: false)
        let content = try #require(preview.content)
        let read = try #require(content.providerContent.task)
        await gate.waitUntilStarted()
        try #require(content.fileView.shownURL == nil)

        if beforeDownload {
            content.fileView.applicationWillResignActive()
            content.fileView.applicationDidBecomeActive()
        }
        gate.finish(.success(()))
        await read.value
        let media = try renderer(in: content)
        await media.loadingTask?.value
        let player = try nativePlayer(in: media)
        if !beforeDownload {
            try #require(player.rate > 0)
            content.fileView.applicationWillResignActive()
            content.fileView.applicationDidBecomeActive()
        }
        #expect(player.rate == 0)
        #expect(try Data(contentsOf: tree.url("copy/delayed.wav")) == wave)

        let next = tree.url("next.wav")
        try wave.write(to: next)
        preview.show(try #require(FileEntry(url: next)), from: browser, present: false)
        let nextMedia = try renderer(in: content)
        await nextMedia.loadingTask?.value
        #expect(try nativePlayer(in: nextMedia).rate > 0)
        #expect(preview.panel?.isVisible == false)
    }

    @Test(arguments: [false, true])
    func systemQuickLookHandoffStopsPendingAudio(fromProvider: Bool) async throws {
        let tree = try TestTree("copy/delayed.wav", "local.wav")
        let wave = MediaFixtures.wave()
        let gate = PreviewReadGate<Void>()
        let provider = PreviewTestProvider(root: tree.url("copy"), files: ["delayed.wav": wave], gates: ["delayed.wav": gate])
        let url = tree.url(fromProvider ? "copy/delayed.wav" : "local.wav")
        if !fromProvider { try wave.write(to: url) }
        var requests = 0
        var windows = BrowserWindows.headless
        windows.openSystemPreview = { _ in requests += 1; return true }
        let environment = try PreviewEnvironment(tree, windows: windows, providers: [provider])
        let browser = BrowserViewController(services: environment.services)
        let preview = environment.services.previews
        defer { preview.close(); gate.finish(.failure(CancellationError())); browser.stopBackgroundWork() }
        environment.preferences.autoplayAudioPreviews = true
        preview.show(try #require(FileEntry(url: url)), from: browser, present: false)
        let content = try #require(preview.content)
        if fromProvider { await gate.waitUntilStarted() }

        content.previewWithMacOS(nil)
        if fromProvider {
            let command = try #require(content.providerContent.commandTask)
            gate.finish(.success(()))
            await command.value
        }
        let systemURL = try #require(content.systemItem.url)
        #expect(requests == 1 && systemURL.lastPathComponent == url.lastPathComponent)
        let media = try renderer(in: content)
        await media.loadingTask?.value
        let player = try nativePlayer(in: media)
        #expect(player.rate == 0 && player.timeControlStatus == .paused)
        #expect(player.currentTime().seconds == 0 && preview.panel?.isVisible == false)
        #expect(try Data(contentsOf: url) == wave)
    }

    @Test(arguments: [false, true])
    func disablingAutoplayDuringLoadLeavesManualPlaybackAvailable(reenable: Bool) async throws {
        let tree = try TestTree("sound.wav")
        let url = tree.url("sound.wav")
        try MediaFixtures.wave().write(to: url)
        let environment = try PreviewEnvironment(tree)
        let preferences = environment.preferences
        let browser = BrowserViewController(services: environment.services)
        let preview = environment.services.previews
        defer { preview.close(); browser.stopBackgroundWork() }
        preferences.autoplayAudioPreviews = true
        preview.show(try #require(FileEntry(url: url)), from: browser, present: false)
        let content = try #require(preview.content)
        let media = try renderer(in: content)
        let load = try #require(media.loadingTask)

        preferences.autoplayAudioPreviews = false
        if reenable { preferences.autoplayAudioPreviews = true }
        await load.value
        let player = try nativePlayer(in: media)
        #expect(player.rate == 0 && player.timeControlStatus == .paused)
        #expect(player.currentTime().seconds == 0)

        media.togglePlay()
        content.fileView.applicationWillResignActive()
        #expect(player.rate > 0 && preview.panel?.isVisible == false)
    }

    @Test(arguments: [false, true])
    func providerCopyDoesNotAutoplayTheSameSelectionAgain(manualPlay: Bool) async throws {
        let tree = try TestTree("copy/sound.wav")
        let wave = MediaFixtures.wave()
        let provider = PreviewTestProvider(root: tree.url("copy"), files: ["sound.wav": wave])
        let environment = try PreviewEnvironment(tree, providers: [provider])
        let browser = BrowserViewController(services: environment.services)
        let preview = environment.services.previews
        defer { preview.close(); browser.stopBackgroundWork() }
        environment.preferences.autoplayAudioPreviews = !manualPlay
        let url = tree.url("copy/sound.wav")
        preview.show(try #require(FileEntry(url: url)), from: browser, present: false)
        let content = try #require(preview.content)
        await content.providerContent.task?.value
        let media = try renderer(in: content)
        await media.loadingTask?.value
        let player = try nativePlayer(in: media)
        try #require(manualPlay ? player.rate == 0 : player.rate > 0)
        media.togglePlay()
        #expect(manualPlay ? player.rate > 0 : player.rate == 0)

        environment.preferences.autoplayAudioPreviews = true
        content.copy(nil)
        let command = try #require(content.providerContent.commandTask)
        await command.value
        let staged = try #require(environment.services.clipboard.read().urls.first)
        #expect(try Data(contentsOf: staged) == wave)
        let reloaded = try renderer(in: content)
        try #require(reloaded !== media)
        await reloaded.loadingTask?.value
        let nextPlayer = try nativePlayer(in: reloaded)
        #expect(player.rate == 0 && nextPlayer.rate == 0 && nextPlayer.timeControlStatus == .paused)
        #expect(nextPlayer.currentTime().seconds == 0)
    }

    private func renderer(in content: PreviewBrowserController) throws -> MediaPreviewView {
        try #require(content.fileView.subviews.compactMap { $0 as? MediaPreviewView }.first)
    }

    private func nativePlayer(in media: MediaPreviewView) throws -> AVPlayer {
        let native = try #require(media.contentView.subviews.compactMap { $0 as? AVPlayerView }.first)
        return try #require(native.player)
    }
}
