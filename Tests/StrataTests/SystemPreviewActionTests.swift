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

    @Test func refusingAnOlderPresentationKeepsTheReplacementPreview() throws {
        let tree = try TestTree("first.txt", "second.txt")
        let first = try #require(FileEntry(url: tree.url("first.txt")))
        let second = try #require(FileEntry(url: tree.url("second.txt")))
        var windows = BrowserWindows.headless
        var replace: (() -> Void)?
        windows.preview = { _, _ in replace?(); return false }
        let environment = try PreviewEnvironment(tree, windows: windows)
        let browser = BrowserViewController(services: environment.services), preview = environment.services.previews
        defer { preview.close() }
        replace = { preview.show(second, from: browser, present: false) }
        preview.show(first, from: browser)
        replace = nil
        #expect(preview.content?.session.root?.url == second.url && preview.panel?.isVisible == false)

        let item = SystemPreviewItem(), source = NSView()
        var accepting = BrowserWindows.headless
        accepting.openSystemPreview = { _ in true }
        windows.openSystemPreview = { _ in
            item.show(second.url, retaining: nil, from: source, windows: accepting)
            return false
        }
        item.show(first.url, retaining: nil, from: source, windows: windows)
        #expect(item.url == second.url)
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
    func archiveExportReleasesItsWorkAfterReplacementOrAReentrantClose(replace: Bool) async throws {
        let tree = try TestTree()
        let archive = tree.url("items.zip")
        let bytes = StoredZIP.make([("chosen.txt", Data("chosen".utf8))])
        try bytes.write(to: archive)
        let environment = try PreviewEnvironment(tree)
        let browser = BrowserViewController(services: environment.services)
        let coordinator = environment.services.previews
        defer { coordinator.close() }
        coordinator.show(try #require(FileEntry(url: archive)), from: browser, present: false)
        let content = try #require(coordinator.content), archiveContent = content.archiveContent
        await content.session.task?.value
        let member = try #require(content.session.roots.first)
        content.session.select(member)
        await archiveContent.task?.value
        let target = try #require(content.commandTarget)
        var exported: URL?
        archiveContent.onReady = { _, _ in coordinator.close() }
        archiveContent.export(target, session: content.session) { exported = $0.url }
        let work = try #require(archiveContent.commandTask)
        if replace {
            try FileManager.default.moveItem(at: archive, to: tree.url("original.zip"))
            try Data("replacement".utf8).write(to: archive)
        }
        await work.value
        #expect(!archiveContent.isLoading && archiveContent.commandTask == nil)
        if replace {
            #expect(exported == nil && coordinator.isOpen && archiveContent.lease == nil)
            #expect((archiveContent.error as? POSIXError)?.code == .ESTALE)
            #expect(try Data(contentsOf: tree.url("original.zip")) == bytes && tree.text("items.zip") == "replacement")
        } else {
            let url = try #require(exported)
            #expect(archiveContent.lease == nil && !coordinator.isOpen)
            #expect(!FileManager.default.fileExists(atPath: url.path))
            #expect(try Data(contentsOf: archive) == bytes)
        }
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
