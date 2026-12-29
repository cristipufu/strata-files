import AppKit
import Testing
@testable import Strata
@testable import StrataModel

@MainActor struct SettingsSearchTests {
    @Test func catalogIsCompleteAndPaletteFindsSettingsAndAliasesWithStableIdentities() async throws {
        #expect(Set(SettingsCatalog.entries.map(\.id)) == Set(SettingID.allCases))
        #expect(SettingsCatalog.entries.count == SettingID.allCases.count)
        #expect(SettingsCatalog.entries.allSatisfy { !$0.title.isEmpty && !$0.keywords.isEmpty })
        let tree = try TestTree("folder/file.txt")
        var shown: [SettingID] = []
        let environment = try IndependentEnvironment(showSetting: { shown.append($0) })
        let controller = window(environment, at: tree.url("folder"))
        defer { controller.panes.forEach { $0.stopBackgroundWork() }; controller.window?.contentViewController = nil }
        await controller.browser.directoryReads.task?.value
        let rows = controller.settingItems(), ranker = PaletteRanker()
        ranker.source = rows
        let queries: [(String, SettingID)] = [("zebra", .alternatingRows), ("settings zebra", .alternatingRows),
            ("gitignore", .dimIgnoredFiles),
            ("custom actions", .customActions), ("context menu", .customActions), ("scripts", .customActions),
            ("confirmation", .confirmCustomActions),
            ("verify copies", .verifyCopies), ("filename extensions", .nameExtensions), ("font size", .textSize), ("auto fit width", .fitColumnWidths),
            ("full disk access", .fullDiskAccess), ("settings terminal", .terminalApp), ("icon size", .iconSize),
            ("autoplay", .autoplayVideoPreviews), ("autoplay audio", .autoplayAudioPreviews),
            ("quicklook", .quickLook), ("disks", .separateDevices), ("tabs in each pane", .tabsInPanes)]
        for (query, expected) in queries {
            ranker.rank(query)
            #expect(ranker.results.contains { $0.item.settingID == expected }, "\(query)")
        }
        let row = try #require(rows.first { $0.settingID == .verifyCopies })
        #expect(row.kind == .setting && row.id == .setting(.verifyCopies))
        row.run()
        #expect(shown == [.verifyCopies])
        #expect(controller.settingItems().first { $0.settingID == .verifyCopies }?.id == row.id)
        controller.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: controller.window))
        row.run()
        #expect(shown == [.verifyCopies])
    }

    @Test func folderSettingsRowsFollowTheirOriginAndCannotOpenForANewerVisit() async throws {
        let tree = try TestTree("first/a", "second/b"), environment = try IndependentEnvironment()
        let controller = window(environment, at: tree.url("first"))
        defer { controller.panes.forEach { $0.stopBackgroundWork() }; controller.window?.contentViewController = nil }
        await controller.browser.directoryReads.task?.value
        let row = try #require(controller.settingItems().first { $0.settingID == .iconSize })
        controller.browser.load(tree.url("second")); await controller.browser.directoryReads.task?.value
        row.run()
        #expect(!environment.services.viewOptions.isWindowLoaded || environment.services.viewOptions.window?.isVisible == false)
        #expect(environment.services.viewOptions.settingsFocus.request == nil)
        controller.browser.showResults([], total: 0)
        #expect(!controller.settingItems().contains { $0.settingID?.requiresFolder == true })
        #expect(controller.settingItems().contains { $0.settingID == .nameExtensions })
        #expect(tree.snapshot() == ["first/", "first/a", "second/", "second/b"])
    }

    @Test func everyAppSettingOpensItsNativeTabAndBringsItsControlIntoViewWithoutChangingPreferences() async throws {
        let environment = try IndependentEnvironment()
        defer { withExtendedLifetime(environment) {} }
        let controller = environment.settingsWindow()
        let window = try #require(controller.window)
        defer { window.close() }
        let tabs = try #require(window.contentViewController as? NSTabViewController)
        let verify = environment.preferences.verifyCopies, mode = environment.preferences.viewMode, size = environment.preferences.nameTextSize
        for entry in SettingsCatalog.entries where entry.page != .viewOptions {
            controller.reveal(entry.id, present: false)
            let anchor = try await anchor(entry.id, in: window, focus: controller.settingsFocus)
            #expect((tabs.tabViewItems[tabs.selectedTabViewItemIndex].identifier as? String) == entry.page.rawValue)
            try expectVisible(anchor, id: entry.id)
            #expect(!window.isVisible)
        }
        #expect(environment.preferences.verifyCopies == verify && environment.preferences.viewMode == mode && environment.preferences.nameTextSize == size)
        window.close()
        #expect(controller.settingsFocus.request == nil)
    }

    @Test func everyViewOptionRevealsItsNativeControlAndClosingCancelsTheHighlight() async throws {
        let tree = try TestTree("folder/a"), environment = try IndependentEnvironment()
        let browser = BrowserViewController(services: environment.services)
        defer { browser.stopBackgroundWork() }
        browser.view.frame = NSRect(x: 0, y: 0, width: 1000, height: 700)
        browser.load(tree.url("folder")); await browser.directoryReads.task?.value
        let controller = environment.services.viewOptions, window = try #require(controller.window)
        defer { window.close() }
        let before = browser.folderPresentation
        for entry in SettingsCatalog.entries where entry.page == .viewOptions {
            controller.reveal(entry.id, for: browser, present: false)
            let anchor = try await anchor(entry.id, in: window, focus: controller.settingsFocus)
            try expectVisible(anchor, id: entry.id)
            #expect(!window.isVisible)
        }
        #expect(browser.folderPresentation == before)
        window.close()
        #expect(controller.settingsFocus.request == nil && browser.folderOptions == nil)
    }

    @Test func theOpenDimmingSwitchFollowsItsOwnBrowserAndWritesBackOnTheFirstClick() async throws {
        let environment = try IndependentEnvironment(), other = try IndependentEnvironment()
        let settings = environment.settingsWindow()
        let window = try #require(settings.window)
        let browser = BrowserViewController(services: environment.services)
        defer { window.close(); browser.stopBackgroundWork() }
        settings.reveal(.dimIgnoredFiles, present: false)
        let marker = try await anchor(.dimIgnoredFiles, in: window, focus: settings.settingsFocus)
        try #require(try toggle(at: marker, in: window).state == .on)
        browser.toggleDimIgnoredFiles(nil)
        let refreshed = try await anchor(.dimIgnoredFiles, in: window, focus: settings.settingsFocus)
        let control = try toggle(at: refreshed, in: window)
        #expect(!environment.preferences.dimsIgnoredFiles && other.preferences.dimsIgnoredFiles)
        #expect(control.state == .off)
        control.performClick(nil)
        #expect(environment.preferences.dimsIgnoredFiles && !window.isVisible)
        let item = StrataCommand.toggleDimIgnoredFiles.menuItem()
        #expect(browser.validateMenuItem(item) && item.state == .on)
    }

    @Test func quickLookSwitchWritesTheSettingsWindowsOwnPreference() async throws {
        let environment = try IndependentEnvironment(), other = try IndependentEnvironment()
        let settings = environment.settingsWindow()
        let window = try #require(settings.window)
        defer { window.close() }
        settings.reveal(.quickLook, present: false)
        let marker = try await anchor(.quickLook, in: window, focus: settings.settingsFocus)
        let toggle = try toggle(at: marker, in: window)
        try #require(!window.isVisible && toggle.state == .off)
        toggle.performClick(nil)
        #expect(environment.preferences.useSystemQuickLook && !other.preferences.useSystemQuickLook)
        toggle.performClick(nil)
        #expect(!environment.preferences.useSystemQuickLook && !window.isVisible)
    }

    @Test func audioAutoplaySwitchPersistsIndependentlyOfVideoAutoplay() async throws {
        let environment = try IndependentEnvironment(), other = try IndependentEnvironment()
        let preferences = environment.preferences
        let settings = environment.settingsWindow()
        let window = try #require(settings.window)
        defer { window.close() }
        settings.reveal(.autoplayAudioPreviews, present: false)
        let marker = try await anchor(.autoplayAudioPreviews, in: window, focus: settings.settingsFocus)
        let toggle = try toggle(at: marker, in: window)
        #expect(!window.isVisible && toggle.state == .off)
        toggle.performClick(nil)
        let reopened = Prefs(defaults: preferences.defaults, domainName: preferences.domainName)
        #expect(reopened.autoplayAudioPreviews && !reopened.autoplayVideoPreviews)
        #expect(!other.preferences.autoplayAudioPreviews)
        toggle.performClick(nil)
        #expect(!reopened.autoplayAudioPreviews)
    }

    @Test func columnFitSwitchPersistsAndResizesOnlyWindowsSharingItsPreferences() async throws {
        let tree = try TestTree("folder/file")
        let environment = try IndependentEnvironment(), other = try IndependentEnvironment()
        let owner = BrowserViewController(services: environment.services)
        let shared = BrowserViewController(services: environment.services)
        let isolated = BrowserViewController(services: other.services)
        let browsers = [owner, shared, isolated]
        defer { browsers.forEach { $0.stopBackgroundWork() } }
        var roots: [ColumnPane] = []
        for browser in browsers {
            browser.view.frame = NSRect(x: 0, y: 0, width: 900, height: 440)
            browser.setMode(.columns, remember: false)
            browser.load(tree.url("folder"))
            await browser.directoryReads.task?.value
            browser.view.layoutSubtreeIfNeeded()
            let scroll = try #require(browser.columns.view as? NSScrollView)
            roots.append(try #require(scroll.documentView?.subviews.compactMap { $0 as? ColumnPane }.first))
        }
        let panel = environment.services.viewOptions
        let window = try #require(panel.window)
        defer { window.close() }
        panel.reveal(.fitColumnWidths, for: owner, present: false)
        let marker = try await anchor(.fitColumnWidths, in: window, focus: panel.settingsFocus)
        let toggle = try toggle(at: marker, in: window)
        #expect(toggle.state == .off)
        toggle.performClick(nil)
        for pane in roots { await pane.widthTask?.value }
        let reopened = Prefs(defaults: environment.preferences.defaults, domainName: environment.preferences.domainName)
        #expect(reopened.fitColumnWidths && !other.preferences.fitColumnWidths)
        #expect(roots[0].frame.width == roots[1].frame.width && roots[0].frame.width < roots[2].frame.width)
        #expect(roots[2].frame.width == isolated.columns.defaultColumnWidth)
        #expect(tree.snapshot() == ["folder/", "folder/file"])
    }

    private func toggle(at marker: NSView, in window: NSWindow) throws -> NSSwitch {
        let content = try #require(window.contentView)
        let bounds = marker.convert(marker.bounds, to: content)
        return try #require(switches(in: content).first { control in
            bounds.contains(content.convert(NSPoint(x: control.bounds.midX, y: control.bounds.midY), from: control))
        })
    }

    private func switches(in view: NSView) -> [NSSwitch] {
        if let control = view as? NSSwitch { return [control] }
        return view.subviews.flatMap { switches(in: $0) }
    }

    @Test func replacedAnchorCallbacksAndRetiredRequestsCannotWinOrKeepTheirOwnerAlive() async throws {
        let focus = SettingsFocus(), first = NSView(), replacement = NSView()
        let entry = try #require(SettingsCatalog.entry(for: .verifyCopies))
        focus.register(first, for: entry.id)
        focus.reveal(entry)
        focus.register(replacement, for: entry.id)
        focus.unregister(first, for: entry.id)
        #expect(focus.anchor(for: entry.id) === replacement)
        let next = try #require(SettingsCatalog.entry(for: .textSize))
        focus.reveal(next)
        #expect(focus.request?.entry.id == next.id)
        focus.clear()
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        #expect(focus.request == nil)
        final class WeakFocus { weak var value: SettingsFocus? }
        let released = WeakFocus()
        var pending: SettingsFocus? = SettingsFocus()
        released.value = pending
        pending?.reveal(entry)
        autoreleasepool { pending = nil }
        #expect(released.value == nil)
    }

    @Test func settingsKeepTheirSelectionWhenLateFileResultsHaveTheSameTitle() async throws {
        let ranker = PaletteRanker()
        let setting = PaletteItem(title: "Verify copies", subtitle: "General", icon: NSImage(), kind: .setting, settingID: .verifyCopies) {}
        let file = PaletteItem(title: "Verify copies", subtitle: "A file", icon: NSImage(), kind: .match,
            fixedScore: 999, url: URL(filePath: "/synthetic/Verify copies.md")) {}
        ranker.source = [setting]
        ranker.lateItems = { _ in [file] }
        ranker.selectedIdentity = { setting.id }
        var kept: PaletteItem.ID?
        ranker.lateArrived = { kept = $0 }
        ranker.rank("verify")
        ranker.rowChosen = true
        await ranker.late?.value
        #expect(ranker.results.count == 2 && Set(ranker.results.map(\.item.id)).count == 2)
        #expect(kept == .setting(.verifyCopies))
        ranker.cancel()
    }

    private func window(_ environment: IndependentEnvironment, at folder: URL) -> BrowserWindowController {
        let controller = BrowserWindowController(location: folder, secondPane: folder, services: environment.services)
        controller.window?.setFrameAutosaveName(""); controller.split.splitView.autosaveName = nil
        return controller
    }

    private func anchor(_ id: SettingID, in window: NSWindow, focus: SettingsFocus) async throws -> NSView {
        for _ in 0..<100 {
            window.contentView?.layoutSubtreeIfNeeded()
            if let view = focus.anchor(for: id), view.window === window, view.bounds.height > 0 {
                await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
                if view.window === window, fullyVisible(view) { return view }
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        return try #require(focus.anchor(for: id), "No native anchor for \(id.rawValue)")
    }

    private func fullyVisible(_ anchor: NSView) -> Bool {
        let visible = anchor.visibleRect.insetBy(dx: -1, dy: -1)
        return !anchor.bounds.isEmpty && visible.intersects(anchor.bounds)
            && visible.minY <= anchor.bounds.minY && visible.maxY >= anchor.bounds.maxY
    }

    private func expectVisible(_ anchor: NSView, id: SettingID) throws {
        _ = try #require(anchor.enclosingScrollView, "No scroll view for \(id.rawValue)")
        #expect(fullyVisible(anchor), "\(id.rawValue) bounds \(anchor.bounds), visible through all ancestors \(anchor.visibleRect)")
    }
}
