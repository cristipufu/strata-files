import AppKit
import Quartz
import Testing
@testable import Strata
@testable import StrataFiles
@testable import StrataModel

@Suite(.archiveWorkerApp)
struct SystemPreviewActionTests {
    @Test func oneOffBrowserActionUsesTheSelectionAndPreservesTheSpacePreference() async throws {
        let tree = try TestTree("folder/document.bin", "folder/other.txt")
        var requests: [NSView] = []
        var windows = BrowserWindows.headless
        windows.openSystemPreview = { requests.append($0); return true }
        let environment = try PreviewEnvironment(tree, windows: windows)
        let browser = BrowserViewController(services: environment.services)
        _ = browser.view
        defer { browser.stopBackgroundWork() }
        browser.load(tree.url("folder"))
        await browser.directoryReads.task?.value
        browser.select([])
        browser.previewWithMacOS(nil)
        #expect(requests.isEmpty)
        let chosen = tree.url("folder/document.bin")
        browser.select([chosen])
        browser.previewWithMacOS(nil)
        #expect(requests.count == 1 && requests.first === browser.focusView)
        #expect(browser.previewPanel(nil, previewItemAt: 0)?.previewItemURL == chosen)
        #expect(!environment.preferences.useSystemQuickLook)
        browser.toggleQuickLook(nil)
        #expect(environment.services.previews.isOpen && requests.count == 1)
    }

    @Test func nativePreviewKeepsTheChosenArchiveMemberUntilItsOwnerCloses() async throws {
        let tree = try TestTree("samples.zip")
        let bytes = Data("the chosen text".utf8)
        let archive = tree.url("samples.zip")
        let original = StoredZIP.make([("chosen.txt", bytes), ("other.txt", Data("other".utf8))])
        try original.write(to: archive)
        var requests = 0
        var windows = BrowserWindows.headless
        windows.openSystemPreview = { _ in requests += 1; return true }
        let environment = try PreviewEnvironment(tree, windows: windows)
        let browser = BrowserViewController(services: environment.services)
        let coordinator = environment.services.previews
        coordinator.show(try #require(FileEntry(url: archive)), from: browser, present: false)
        let content = try #require(coordinator.content)
        let native = content.systemItem
        let root = try #require(content.commandTarget)
        content.previewWithMacOS(nil)
        await content.session.task?.value
        #expect(native.url == archive && requests == 1)
        #expect(native.numberOfPreviewItems(in: nil) == 1)
        #expect(native.previewPanel(nil, previewItemAt: -1) == nil && native.previewPanel(nil, previewItemAt: 1) == nil)
        let member = try #require(content.session.roots.first { $0.name == "chosen.txt" })
        content.session.select(member)
        #expect(native.numberOfPreviewItems(in: nil) == 0)
        coordinator.perform(.systemQuickLook, target: root)
        #expect(native.url == nil && requests == 1)
        content.previewWithMacOS(nil)
        await content.archiveContent.commandTask?.value
        let exported = try #require(native.previewPanel(nil, previewItemAt: 0)?.previewItemURL)
        #expect(exported.lastPathComponent == member.name && requests == 2)
        #expect(try Data(contentsOf: exported) == bytes)
        #expect(coordinator.panel?.isVisible == false)
        coordinator.close()
        #expect(native.url == nil && !FileManager.default.fileExists(atPath: exported.path))
        #expect(try Data(contentsOf: archive) == original)
    }

    @Test(arguments: [true, false])
    func providerPreviewOwnsItsExportAndReleasesItOnRefusalOrClose(accepted: Bool) async throws {
        let tree = try TestTree("copy/note.txt", "copy/other.txt")
        let chosen = tree.url("copy/note.txt"), bytes = Data("downloaded".utf8)
        let provider = PreviewTestProvider(root: tree.url("copy"), files: ["note.txt": bytes, "other.txt": Data()])
        var windows = BrowserWindows.headless
        var requests = 0
        windows.openSystemPreview = { _ in requests += 1; return accepted }
        let environment = try PreviewEnvironment(tree, windows: windows, providers: [provider])
        let browser = BrowserViewController(services: environment.services)
        let coordinator = environment.services.previews
        coordinator.show(try #require(FileEntry(url: chosen)), from: browser, present: false)
        let content = try #require(coordinator.content)
        await content.providerContent.task?.value
        content.previewWithMacOS(nil)
        await content.providerContent.commandTask?.value
        #expect(requests == 1 && !environment.preferences.useSystemQuickLook)
        content.session.fetched(try #require(FileEntry(url: chosen)))
        let exported = content.systemItem.url
        if accepted {
            let url = try #require(exported)
            #expect(url != chosen && url.lastPathComponent == chosen.lastPathComponent)
            #expect(try Data(contentsOf: url) == bytes)
        } else {
            #expect(exported == nil)
        }
        coordinator.close()
        if let exported { #expect(!FileManager.default.fileExists(atPath: exported.path)) }
        #expect(try Data(contentsOf: chosen) == bytes)
        #expect(provider.isPlaceholder(tree.url("copy/other.txt")))
    }
}
