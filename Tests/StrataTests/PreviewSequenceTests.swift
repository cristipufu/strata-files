import AppKit
import Testing
@testable import Strata
@testable import StrataModel

struct PreviewSequenceTests {
    @Test func navigationAndTheIndexSheetUseOnlyTheOrderedSelection() async throws {
        let tree = try TestTree("folder/a.txt", "folder/b.txt", "folder/c.txt", "folder/d.txt")
        let environment = try PreviewEnvironment(tree)
        let browser = BrowserViewController(services: environment.services)
        _ = browser.view
        defer { browser.stopBackgroundWork() }
        browser.load(tree.url("folder"))
        await browser.directoryReads.task?.value
        browser.select([tree.url("folder/d.txt"), tree.url("folder/b.txt"), tree.url("folder/a.txt")])
        let selected = browser.selectedURLs
        try #require(selected.count == 3)
        browser.toggleQuickLook(nil)
        let coordinator = environment.services.previews
        defer { coordinator.close() }
        let content = try #require(coordinator.content), panel = try #require(coordinator.panel)
        let sequence = content.sequence
        #expect(sequence.entries.map(\.url) == selected)
        #expect(content.session.root?.url == selected.first && !panel.isVisible)
        try press(panel, key: 124, text: "\u{F703}")
        #expect(sequence.position == 1 && content.session.root?.url == selected[1])

        try press(panel, key: KeyCode.returnKey, text: "\r", modifiers: .command)
        let index = try #require(content.indexSheet)
        #expect(index.items.compactMap { $0.entry?.url } == selected)
        #expect(content.fileView.shownURL == nil && content.session.isClosed)
        index.collection.selectionIndexPaths = [IndexPath(item: 2, section: 0)]
        index.collection.onActivate?()
        #expect(content.indexSheet == nil && content.session.root?.url == selected[2])
        sequence.choose(20)
        sequence.choose(-1)
        #expect(content.session.root?.url == selected[2] && browser.selectedURLs == selected)

        browser.select([selected[1], selected[2]])
        coordinator.selectionChanged(in: browser)
        #expect(sequence.current?.url == selected[2] && sequence.position == 1)
        sequence.toggleIndex()
        try press(panel, key: KeyCode.returnKey, text: "\r", modifiers: .command)
        #expect(content.indexSheet == nil && content.session.root?.url == selected[2])
        index.onClose?()
        #expect(!sequence.showsIndex)
        browser.select([])
        coordinator.selectionChanged(in: browser)
        #expect(!coordinator.isOpen && sequence.entries.isEmpty && !panel.isVisible)
    }

    @Test func slideshowAdvancesPausesAndRejectsLateTicksAfterReplacement() async throws {
        let tree = try TestTree("a", "b", "c")
        let entries = try ["a", "b", "c"].map { name in try #require(FileEntry(url: tree.url(name))) }
        let gate = PreviewReadGate<Void>()
        let sequence = PreviewSequence { try await gate.read() }
        var fullscreen: [Bool] = []
        sequence.onFullScreen = { fullscreen.append($0) }
        sequence.replace(with: entries, preservingCurrent: false)
        sequence.onItem = { entry in
            if entry.url == entries[1].url { sequence.togglePlayback() }
        }
        sequence.togglePlayback()
        let playback = try #require(sequence.playback)
        await gate.waitUntilStarted()
        gate.finish(.success(()))
        await playback.value
        #expect(sequence.position == 1 && sequence.playback == nil && sequence.inSlideshow)
        #expect(fullscreen == [true])

        sequence.onItem = nil
        let late = PreviewReadGate<Void>()
        let replacement = PreviewSequence { try await late.read() }
        replacement.replace(with: entries, preservingCurrent: false)
        replacement.togglePlayback()
        let old = try #require(replacement.playback)
        await late.waitUntilStarted()
        replacement.replace(with: [entries[2], entries[0]], preservingCurrent: false)
        late.finish(.success(()))
        await old.value
        #expect(replacement.position == 0 && replacement.current?.url == entries[2].url)
        #expect(!replacement.inSlideshow && replacement.playback == nil)
        sequence.endSlideshow()
        #expect(fullscreen == [true, false])
    }

    @Test func closingAnIndexOrSlideshowReleasesItsOwnedWorkWithoutEnteringFullScreen() throws {
        let tree = try TestTree("a", "b")
        var requests: [NSWindow] = [], windows = BrowserWindows.headless
        windows.togglePreviewFullScreen = { requests.append($0) }
        let environment = try PreviewEnvironment(tree, windows: windows)
        let browser = BrowserViewController(services: environment.services)
        let coordinator = environment.services.previews
        let entries = try ["a", "b"].map { name in try #require(FileEntry(url: tree.url(name))) }
        coordinator.show(entries, from: browser, present: false)
        let panel = try #require(coordinator.panel), content = try #require(coordinator.content)
        content.sequence.togglePlayback()
        let pending = try #require(content.sequence.playback)
        #expect(requests == [panel] && !panel.isVisible)
        coordinator.close()
        #expect(pending.isCancelled && content.sequence.entries.isEmpty && !panel.isVisible)
    }

    @Test func aReversedFullScreenRequestWaitsForAppKitToFinishItsTransition() {
        var fullScreen = PreviewFullScreen()
        func request(_ target: Bool, current: Bool) -> Bool { fullScreen.request(target, current: current) }
        func finish(_ current: Bool) -> Bool { fullScreen.didChange(to: current) }

        #expect(request(true, current: false))
        fullScreen.willChange()
        #expect(!request(true, current: false))
        #expect(!request(false, current: false))
        #expect(finish(true))
        #expect(!request(false, current: true))
        #expect(!finish(false))
        // A green-button transition also owns the animation until AppKit completes it.
        fullScreen.willChange()
        #expect(!request(true, current: false))
        #expect(!finish(true))
    }

    private func press(_ panel: NSPanel, key: UInt16, text: String, modifiers: NSEvent.ModifierFlags = []) throws {
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
            timestamp: 0, windowNumber: panel.windowNumber, context: nil, characters: text,
            charactersIgnoringModifiers: text, isARepeat: false, keyCode: key))
        panel.sendEvent(event)
    }
}
