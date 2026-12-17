import AppKit
import Testing
@testable import Strata
@testable import StrataArchives
@testable import StrataFiles
@testable import StrataModel
@testable import StrataQueue

@Suite(.serialized) @MainActor struct CompressionOptionsTests {
    private struct Controls {
        let controller: CompressionController
        let password: NSSecureTextField
        let verify: NSSecureTextField
        let separate: NSButton?
        let compress: NSButton
        let cancel: NSButton
        let labels: [NSTextField]

        init(_ controller: CompressionController) throws {
            self.controller = controller
            func contents(of view: NSView) -> [NSView] { [view] + view.subviews.flatMap { contents(of: $0) } }
            let controls = contents(of: controller.view)
            let fields = controls.compactMap { $0 as? NSSecureTextField }
            let buttons = controls.compactMap { $0 as? NSButton }
            password = try #require(fields.first { $0.accessibilityLabel() == "Password" })
            verify = try #require(fields.first { $0.accessibilityLabel() == "Verify" })
            separate = buttons.first { $0.title == "Compress each separately" }
            compress = try #require(buttons.first { $0.keyEquivalent == "\r" })
            cancel = try #require(buttons.first { $0.keyEquivalent == "\u{1b}" })
            labels = controls.compactMap { $0 as? NSTextField }.filter { !$0.isEditable }
        }

        func enter(_ value: String, in field: NSSecureTextField) {
            field.stringValue = value
            controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        }
    }

    @Test func clearingAPasswordClearsVerificationAndRestoresOrdinaryCompression() throws {
        let name = String(repeating: "a", count: 255)
        let item = URL(filePath: "/\(name)", directoryHint: .isDirectory)
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            var submissions = 0
            let sheet = CompressionController(title: "Compress “\(name)”", items: [item], foldersOnly: true) { separately, password in
                #expect(!separately && password == nil)
                submissions += 1
            }
            let view = sheet.view
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: view.fittingSize), styleMask: [.borderless],
                                  backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: appearance)
            window.contentView = view
            defer { window.contentView = nil }
            let controls = try Controls(sheet)
            let overLimit = String(repeating: "x", count: 1025)
            controls.enter(overLimit, in: controls.password)
            controls.enter(overLimit, in: controls.verify)
            #expect(!controls.compress.isEnabled)
            controls.enter("", in: controls.password)
            #expect(controls.compress.isEnabled && !controls.verify.isEnabled && controls.verify.stringValue.isEmpty)
            #expect(controls.labels.contains { $0.stringValue.contains("without encryption") })
            view.layoutSubtreeIfNeeded()
            for control in [controls.password, controls.verify, controls.compress, controls.cancel] + controls.labels {
                let frame = control.convert(control.bounds, to: view)
                #expect(!frame.isEmpty && view.bounds.contains(frame))
            }
            let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            #expect(bitmap.pixelsWide > 0 && bitmap.pixelsHigh > 0)
            controls.compress.performClick(nil)
            #expect(submissions == 1)
        }
    }

    @Test(.archiveWorkerApp) func immediateCompressAndBlankOptionsProduceOrdinaryZIPs() async throws {
        let tree = try TestTree("Photos/picture", "Projects/draft", "Photo/not-selected")
        let before = tree.snapshot()
        let windows = RecordingWindows()
        let environment = try IndependentEnvironment(windows: windows.boundary)
        let owner = try windows.open(tree.root, services: environment.services)
        defer { windows.detach() }
        let browser = owner.browser, queue = environment.services.transfers
        await browser.directoryReads.task?.value
        let selection = [tree.url("Photos"), tree.url("Projects")]
        browser.select(selection)
        let immediate = try #require(browser.contextMenu().items.first { $0.action == StrataCommand.compress.action })
        browser.compress(immediate)
        #expect(windows.sheets.isEmpty)
        let first = try #require(queue.jobs.first as? ArchiveJob)
        await first.finished()
        let combined = try #require(first.result)
        #expect(combined.lastPathComponent == "Archive.zip")
        let inspection = await Archiver.inspect(combined)
        #expect(inspection.complete && !inspection.encrypted)
        await browser.directoryReads.task?.value
        browser.select(selection)
        let options = try #require(owner.paletteCommand(.compressWithOptions))
        options.run()
        await browser.fetches.action?.value
        let controls = try Controls(try #require(windows.sheets.last as? CompressionController))
        #expect(controls.password.stringValue.isEmpty && !controls.verify.isEnabled && controls.compress.isEnabled)
        #expect(controls.separate?.state == .off)
        #expect(controls.labels.contains { $0.stringValue == "Archive.zip" })
        controls.separate?.performClick(nil)
        #expect(controls.labels.contains { $0.stringValue == "Photos.zip, Projects.zip" })
        controls.compress.performClick(nil)
        let jobs = queue.jobs.dropFirst().compactMap { $0 as? ArchiveJob }
        try #require(jobs.count == 2)
        for job in jobs {
            await job.finished()
            let result = try #require(job.result, "\(job.errorMessage ?? "")")
            let inspection = await Archiver.inspect(result)
            #expect(inspection.complete && !inspection.encrypted)
            #expect(job.sources.map { $0.lastPathComponent + ".zip" } == [result.lastPathComponent])
        }
        await browser.directoryReads.task?.value
        #expect(Set(browser.selectedURLs.map(\.lastPathComponent)) == ["Photos.zip", "Projects.zip"])
        #expect(tree.snapshot() == (before + ["Archive.zip", "Photos.zip", "Projects.zip"]).sorted())
    }

    @Test(.archiveWorkerApp) func toolbarSeparatesTheChosenFoldersWithOnePasswordAndNeverReplacesAnotherZIP() async throws {
        let tree = try TestTree("left/a/file", "left/ab/file", "left/a.zip", "left/a 2.zip -> ../right/a.zip",
                                "right/a.zip", "right/ab/file", "out/")
        let before = tree.snapshot()
        let windows = RecordingWindows()
        let environment = try IndependentEnvironment(windows: windows.boundary)
        let owner = try windows.open(tree.url("left"), services: environment.services, second: tree.url("right"))
        defer { windows.detach() }
        let source = owner.browser, other = try #require(owner.otherBrowser)
        await source.directoryReads.task?.value
        await other.directoryReads.task?.value
        source.select([tree.url("left/a"), tree.url("left/ab")])
        let toolbar = try #require(owner.window?.toolbar)
        let ids = [BrowserToolbar.identifier(.compress), BrowserToolbar.identifier(.compressWithOptions)]
        toolbar.itemIdentifiers = ids
        let item = try #require(toolbar.items.last)
        try #require(item.itemIdentifier == BrowserToolbar.identifier(.compressWithOptions))
        owner.performToolbarCommand(item)
        await source.fetches.action?.value
        let controls = try Controls(try #require(windows.sheets.last as? CompressionController))
        let password = "Crème ሀ"
        controls.enter(password, in: controls.password)
        #expect(!controls.compress.isEnabled && controls.verify.isEnabled)
        controls.enter(password.decomposedStringWithCanonicalMapping, in: controls.verify)
        #expect(!controls.compress.isEnabled)
        controls.enter(password, in: controls.verify)
        try #require(controls.compress.isEnabled)
        controls.separate?.performClick(nil)
        owner.window?.makeFirstResponder(other.focusView)
        other.select([tree.url("right/ab")])
        controls.compress.performClick(nil)
        controls.compress.performClick(nil)
        #expect(controls.password.stringValue.isEmpty && controls.verify.stringValue.isEmpty)
        let queue = environment.services.transfers
        let jobs = queue.jobs.compactMap { $0 as? ArchiveJob }
        try #require(jobs.count == 2)
        for job in jobs { await job.finished() }
        let expected = ["left/a 3.zip", "left/ab.zip"].map { tree.url($0).lexicallyStandardized.path }
        #expect(Set(queue.history.entries.flatMap(\.created)) == Set(expected))
        for job in jobs {
            let zip = try #require(job.result, "\(job.errorMessage ?? "")")
            #expect(await Archiver.inspect(zip).encrypted)
            var requests = 0
            let extract = ArchiveJob(.extract(zip, into: tree.url("out")), undo: nil) { _ in
                requests += 1
                return password
            }
            queue.add(extract)
            await extract.finished()
            #expect(requests == 1 && extract.state == .finished)
        }
        #expect(tree.text("left/a.zip") == "left/a.zip" && tree.text("right/a.zip") == "right/a.zip")
        #expect(tree.text("out/a/file") == "left/a/file" && tree.text("out/ab/file") == "left/ab/file")
        #expect(tree.snapshot() == (before + ["left/a 3.zip", "left/ab.zip", "out/a/", "out/a/file", "out/ab/", "out/ab/file"]).sorted())
    }

    @Test func deeperColumnPutsBothZIPsBesideTheSelectedFolders() async throws {
        let tree = try TestTree("nested/a/item", "nested/b/item", "nested/ab/item", "a/item", "b/item")
        let before = tree.snapshot()
        let windows = RecordingWindows()
        let environment = try IndependentEnvironment(windows: windows.boundary)
        let owner = try windows.open(tree.root, services: environment.services)
        defer { windows.detach() }
        let browser = owner.browser
        await browser.directoryReads.task?.value
        browser.setMode(.columns, remember: false)
        browser.select([tree.url("nested")])
        let scroll = try #require(browser.columns.view as? NSScrollView)
        let pane = try #require(scroll.documentView?.subviews.compactMap { $0 as? ColumnPane }.first { !$0.isRoot })
        await pane.directoryReads.task?.value
        browser.select([tree.url("nested/a"), tree.url("nested/b")])
        let options = try #require(browser.contextMenu().items.first { $0.action == StrataCommand.compressWithOptions.action })
        browser.compressWithOptions(options)
        await browser.fetches.action?.value
        let controls = try Controls(try #require(windows.sheets.last as? CompressionController))
        controls.separate?.performClick(nil)
        controls.compress.performClick(nil)
        let jobs = environment.services.transfers.jobs.compactMap { $0 as? ArchiveJob }
        try #require(jobs.count == 2)
        for job in jobs { await job.finished() }
        await browser.directoryReads.task?.value
        await pane.directoryReads.task?.value
        let results = ["nested/a.zip", "nested/b.zip"]
        #expect(Set(browser.selectedURLs.map(\.fileViewKey)) == Set(results.map { tree.url($0).fileViewKey }))
        #expect(tree.snapshot() == (before + results).sorted())
    }

    @Test func staleMenuAndCancelledOrDetachedSheetsCannotEnqueueWork() async throws {
        enum Dismissal: CaseIterable { case cancel, changeSelection, navigate, close }
        let tree = try TestTree("a/file", "b/file", "c.txt")
        let before = tree.snapshot()
        let windows = RecordingWindows()
        let environment = try IndependentEnvironment(windows: windows.boundary)
        let owner = try windows.open(tree.root, services: environment.services)
        defer { windows.detach() }
        let browser = owner.browser
        await browser.directoryReads.task?.value
        browser.select([tree.url("a")])
        let stale = try #require(browser.contextMenu().items.first { $0.action == StrataCommand.compressWithOptions.action })
        browser.select([tree.url("b")])
        browser.compressWithOptions(stale)
        await browser.fetches.action?.value
        #expect(windows.sheets.isEmpty)
        for (index, action) in Dismissal.allCases.enumerated() {
            let selected = action == .cancel ? [tree.url("a")] : [tree.url("a"), tree.url("c.txt")]
            browser.select(selected)
            browser.compressWithOptions(nil)
            await browser.fetches.action?.value
            try #require(windows.sheets.count == index + 1)
            let controls = try Controls(try #require(windows.sheets.last as? CompressionController))
            #expect(controls.separate == nil && controls.password.stringValue.isEmpty)
            controls.enter("discard", in: controls.password)
            controls.enter("discard", in: controls.verify)
            switch action {
            case .cancel: controls.cancel.performClick(nil)
            case .changeSelection:
                browser.select([tree.url("b")])
                browser.select(selected)
            case .navigate: browser.noteNavigationContextChanged()
            case .close: browser.stopBackgroundWork()
            }
            #expect(controls.password.stringValue.isEmpty && controls.verify.stringValue.isEmpty)
            controls.compress.performClick(nil)
        }
        #expect(environment.services.transfers.jobs.isEmpty)
        #expect(windows.alerts.isEmpty && tree.snapshot() == before)
    }
}
