import AppKit
import Testing
@testable import Strata
@testable import StrataFiles
@testable import StrataModel

/// New Tab follows the setting as it is now; Close takes the focused side's tab only as the menu command and only
/// while that side has several, Close Window takes the window; Show Next and Previous Tab stay within the focused
/// side; and none of them runs while the window waits for an answer.
@MainActor struct PaneTabCommandTests {
    private static let files = ["a/", "a/one.txt", "a/sub/", "b/", "b/two.txt", "c/"]

    @MainActor private final class Fixture {
        let tree: TestTree
        let windows = RecordingWindows()
        let environment: IndependentEnvironment
        let controller: BrowserWindowController

        init(secondPane: String? = nil, tabsInPanes: Bool? = nil) throws {
            tree = try TestTree(PaneTabCommandTests.files)
            environment = try IndependentEnvironment(windows: windows.boundary)
            if let tabsInPanes { environment.preferences.tabsInPanes = tabsInPanes }
            _ = NSApplication.shared
            controller = try windows.open(tree.url("a"), services: environment.services, second: secondPane.map(tree.url))
            controller.window?.setFrameAutosaveName("")
        }

        var preferences: Prefs { environment.services.preferences }

        var window: BrowserWindow {
            get throws { try #require(controller.window as? BrowserWindow) }
        }

        func url(_ path: String) -> URL { tree.url(path) }

        func loaded() async {
            for controller in windows.opened {
                for pane in controller.allPanes { await pane.browser.directoryReads.task?.value }
            }
        }

        func close() { windows.detach() }
    }

    private func short(_ url: URL) -> String { PathSpelling.short(url) }

    private func valid(_ command: StrataCommand, in controller: BrowserWindowController) -> Bool {
        controller.validateMenuItem(command.menuItem())
    }

    private func offered(_ command: StrataCommand, by controller: BrowserWindowController) -> Bool {
        controller.commandItems().contains { $0.commandID == command.id }
    }

    // MARK: - New Tab

    @Test func newTabsDefaultToTheFocusedSideAndKeepBothPaths() async throws {
        let fixture = try Fixture(secondPane: "b")
        defer { fixture.close() }
        let controller = fixture.controller
        await fixture.loaded()
        let left = controller.panes[0], right = controller.panes[1]
        #expect(!controller.showsTabStrips)
        try #require(controller.focusTab(right))
        controller.newWindowForTab(nil)
        await fixture.loaded()
        #expect(fixture.windows.opened.count == 1)
        #expect(controller.sides.map { $0.tabs.count } == [1, 2])
        #expect(controller.panes[0] === left && controller.pane !== right)
        #expect(controller.sides[1].tabs.first === right)
        #expect(controller.showsTabStrips && controller.toolbarItems.pathBar?.isHidden == true)
        #expect(controller.panes.allSatisfy { !$0.host.pathBar.isHidden })
        #expect(controller.panes.compactMap { $0.host.pathBar.url.map(short) } == [short(fixture.url("a")), short(fixture.url("b"))])
        #expect(fixture.tree.snapshot() == Self.files)
    }

    @Test func newTabFollowsTheSetting() async throws {
        let fixture = try Fixture(tabsInPanes: false)
        defer { fixture.close() }
        let controller = fixture.controller
        await fixture.loaded()
        let window = try fixture.window

        controller.newWindowForTab(nil)
        #expect(fixture.windows.opened.count == 2 && controller.allPanes.count == 1)
        #expect(fixture.environment.services.windows.tabs(window).count == 2, "A native tab after this window.")

        fixture.preferences.tabsInPanes = true
        controller.newWindowForTab(nil)
        #expect(fixture.windows.opened.count == 2, "No window is presented any more.")
        #expect(controller.allPanes.count == 2 && controller.sides[0].shown == 1 && controller.pane === controller.sides[0].tabs[1])
        #expect(short(controller.pane.location) == short(fixture.url("a")))
        controller.split.sidebar.onOpenInNewTab?(fixture.url("b"))
        #expect(fixture.windows.opened.count == 2 && controller.allPanes.count == 3)
        #expect(short(controller.pane.location) == short(fixture.url("b")) && controller.sides[0].shown == 2)

        fixture.preferences.tabsInPanes = false
        controller.newWindowForTab(nil)
        #expect(fixture.windows.opened.count == 3 && controller.allPanes.count == 3)
        controller.split.sidebar.onOpenInNewTab?(fixture.url("c"))
        #expect(fixture.windows.opened.count == 4 && controller.allPanes.count == 3)
        let last = try #require(fixture.windows.opened.last)
        #expect(short(last.location) == short(fixture.url("c")))
        await fixture.loaded()
        #expect(fixture.tree.snapshot() == Self.files)
    }

    @Test func twoEnvironmentsKeepTheirOwnSetting() async throws {
        let inPanes = try Fixture()
        let native = try Fixture(tabsInPanes: false)
        defer {
            inPanes.close()
            native.close()
        }
        await inPanes.loaded()
        await native.loaded()
        inPanes.controller.newWindowForTab(nil)
        native.controller.newWindowForTab(nil)
        #expect(inPanes.windows.opened.count == 1 && inPanes.controller.allPanes.count == 2)
        #expect(native.windows.opened.count == 2 && native.controller.allPanes.count == 1)
        #expect(!native.preferences.tabsInPanes && inPanes.preferences.tabsInPanes)
        await inPanes.loaded()
        await native.loaded()
        #expect(inPanes.tree.snapshot() == Self.files && native.tree.snapshot() == Self.files)
    }

    // MARK: - Close and Close Window

    @Test func closeTakesTheTabOnlyAsACommandAndOnlyWithSeveral() async throws {
        let fixture = try Fixture(tabsInPanes: false)
        defer { fixture.close() }
        let controller = fixture.controller
        await fixture.loaded()
        let window = try fixture.window
        let first = controller.pane
        let senders: [Any?] = [NSMenuItem(), nil, NSButton()]
        #expect(senders.allSatisfy { !window.closesTab(for: $0) })

        let second = try #require(controller.openPaneTab(at: fixture.url("b")))
        await fixture.loaded()
        #expect(window.closesTab(for: NSMenuItem()))
        #expect(!window.closesTab(for: nil) && !window.closesTab(for: NSButton()))
        window.performClose(NSMenuItem())
        #expect(controller.allPanes.count == 1 && controller.pane === first && !controller.isClosed)
        #expect(controller.allPanes.allSatisfy { $0 !== second })
        #expect(senders.allSatisfy { !window.closesTab(for: $0) })

        // A native tab group whose front window has two pane tabs: only that tab closes.
        controller.newWindowForTab(nil)
        let front = try #require(fixture.windows.opened.last)
        try #require(front !== controller)
        await fixture.loaded()
        try #require(front.openPaneTab(at: fixture.url("b")) != nil)
        await fixture.loaded()
        let frontWindow = try #require(front.window as? BrowserWindow)
        frontWindow.performClose(NSMenuItem())
        #expect(front.allPanes.count == 1 && !front.isClosed && !controller.isClosed)
        #expect(fixture.environment.services.windows.tabs(frontWindow).count == 2)
        #expect(fixture.tree.snapshot() == Self.files)
    }

    @Test func closeReadsCloseTabWhileItClosesOne() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let controller = fixture.controller
        await fixture.loaded()
        let window = try fixture.window
        let closeTab = BrowserWindow.closeTitle(closesTab: true), closeWindow = BrowserWindow.closeTitle(closesTab: false)
        try #require(closeTab != closeWindow)
        let close = NSMenuItem(title: "", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        let windowItem = StrataCommand.closeWindow.menuItem()
        let menu = NSMenu()
        menu.addItem(close)
        menu.addItem(windowItem)

        _ = window.validateMenuItem(close)
        #expect(close.title == closeWindow)
        #expect(!controller.validateMenuItem(windowItem) && windowItem.isHidden)

        try #require(controller.openPaneTab(at: fixture.url("b")) != nil)
        await fixture.loaded()
        #expect(window.validateMenuItem(close) && close.title == closeTab)
        #expect(controller.validateMenuItem(windowItem) && !windowItem.isHidden)

        // The menu shows what Close does in the window it acts on, a browser window or any other.
        close.title = ""
        windowItem.isHidden = true
        CloseMenu(currentWindow: { window }).menuNeedsUpdate(menu)
        #expect(close.title == closeTab && !windowItem.isHidden)
        CloseMenu(currentWindow: { NSWindow() }).menuNeedsUpdate(menu)
        #expect(close.title == closeWindow && windowItem.isHidden)
        CloseMenu(currentWindow: { nil }).menuNeedsUpdate(menu)
        #expect(close.title == closeWindow && windowItem.isHidden)

        // Close Window closes the window as it is, both tabs and all: they stop as the window closes.
        let tabs = controller.allPanes
        controller.closeBrowserWindow(windowItem)
        #expect(controller.isClosed)
        #expect(controller.allPanes.count == 2 && zip(controller.allPanes, tabs).allSatisfy { $0 === $1 })
        #expect(fixture.tree.snapshot() == Self.files)
    }

    // MARK: - Next and previous

    @Test func nextAndPreviousTabWrapWithinTheFocusedSide() async throws {
        let fixture = try Fixture(secondPane: "c", tabsInPanes: false)
        defer { fixture.close() }
        let controller = fixture.controller
        await fixture.loaded()
        let right = controller.sides[1].pane
        let first = controller.sides[0].pane
        controller.window?.makeFirstResponder(first.browser.focusView)
        try #require(controller.pane === first)
        let second = try #require(controller.openPaneTab(at: fixture.url("b")))
        let third = try #require(controller.openPaneTab(at: fixture.url("a/sub")))
        await fixture.loaded()
        try #require(controller.sides[0].tabs.map(ObjectIdentifier.init) == [first, second, third].map(ObjectIdentifier.init))
        #expect(valid(.showNextTab, in: controller) && valid(.showPreviousTab, in: controller))

        var shown: [Pane] = []
        for _ in 0..<3 {
            controller.showNextPaneTab(nil)
            shown.append(controller.pane)
            #expect(controller.sides[1].pane === right && controller.sides[1].tabs.count == 1)
            #expect(controller.sides[0].pane === controller.pane)
        }
        #expect(shown.map(ObjectIdentifier.init) == [first, second, third].map(ObjectIdentifier.init))
        controller.showPreviousPaneTab(nil)
        #expect(controller.pane === second && controller.sides[1].pane === right)
        controller.showPreviousPaneTab(nil)
        controller.showPreviousPaneTab(nil)
        #expect(controller.pane === third && controller.sides[1].pane === right)

        // The right side has one tab and the window no native ones: nothing to show next.
        controller.window?.makeFirstResponder(right.browser.focusView)
        try #require(controller.pane === right)
        #expect(!valid(.showNextTab, in: controller) && !valid(.showPreviousTab, in: controller))
        controller.showNextPaneTab(nil)
        #expect(controller.pane === right && controller.sides[0].pane === third)

        // Native tabs: the commands reach them.
        controller.newWindowForTab(nil)
        #expect(valid(.showNextTab, in: controller) && valid(.showPreviousTab, in: controller))
        await fixture.loaded()
        #expect(fixture.tree.snapshot() == Self.files)
    }

    // MARK: - Move Tab to Other Pane

    @Test func moveTabToOtherPaneNeedsTwoPanesAndAnotherTab() async throws {
        let single = try Fixture()
        defer { single.close() }
        await single.loaded()
        try #require(single.controller.openPaneTab(at: single.url("b")) != nil)
        #expect(!valid(.moveTabToOtherPane, in: single.controller))
        single.controller.moveTabToOtherPane(nil)
        #expect(single.controller.sides.count == 1 && single.controller.allPanes.count == 2)

        let fixture = try Fixture(secondPane: "c")
        defer { fixture.close() }
        let controller = fixture.controller
        await fixture.loaded()
        let left = controller.sides[0].pane
        controller.window?.makeFirstResponder(left.browser.focusView)
        try #require(controller.pane === left)
        #expect(!valid(.moveTabToOtherPane, in: controller), "A side's only tab stays.")
        let moving = try #require(controller.openPaneTab(at: fixture.url("b")))
        await fixture.loaded()
        #expect(valid(.moveTabToOtherPane, in: controller))
        controller.moveTabToOtherPane(nil)
        #expect(controller.sides[0].tabs.count == 1 && controller.sides[0].pane === left)
        #expect(controller.sides[1].tabs.count == 2 && controller.sides[1].pane === moving && controller.pane === moving)
        #expect(single.tree.snapshot() == Self.files && fixture.tree.snapshot() == Self.files)
    }

    // MARK: - Refusals and the palette

    @Test func commandsAreRefusedWhileASheetIsAttached() async throws {
        let fixture = try Fixture(secondPane: "c")
        defer { fixture.close() }
        let controller = fixture.controller
        await fixture.loaded()
        let window = try fixture.window
        controller.window?.makeFirstResponder(controller.sides[0].pane.browser.focusView)
        let second = try #require(controller.openPaneTab(at: fixture.url("b")))
        await fixture.loaded()
        let close = NSMenuItem(title: "", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        let commands: [StrataCommand] = [.closeWindow, .showNextTab, .showPreviousTab, .moveTabToOtherPane]
        try #require(commands.allSatisfy { valid($0, in: controller) } && window.validateMenuItem(close))

        // The confirmation stands in for its sheet: a window on screen is what AppKit needs to attach a real one.
        var answer: ((String) -> Void)?
        second.browser.renameItem(fixture.url("b/two.txt"), to: "two.md") { _, _, _, commit in answer = commit }
        try #require(answer != nil && !controller.canChangeTabs)
        #expect(commands.allSatisfy { !valid($0, in: controller) && !offered($0, by: controller) })
        #expect(!window.validateMenuItem(close))
        window.performClose(NSMenuItem())
        controller.showNextPaneTab(nil)
        controller.showPreviousPaneTab(nil)
        controller.moveTabToOtherPane(nil)
        controller.closeBrowserWindow(nil)
        #expect(!controller.isClosed && controller.sides[0].tabs.count == 2 && controller.sides[1].tabs.count == 1)
        #expect(controller.sides[0].pane === second && controller.pane === second)
        answer = nil
        #expect(controller.canChangeTabs && commands.allSatisfy { valid($0, in: controller) })
        #expect(fixture.tree.snapshot() == Self.files)
    }

    @Test func paletteListsTheNewCommands() async throws {
        let fixture = try Fixture(secondPane: "c")
        defer { fixture.close() }
        let controller = fixture.controller
        await fixture.loaded()
        let left = controller.sides[0].pane
        controller.window?.makeFirstResponder(left.browser.focusView)
        let commands: [StrataCommand] = [.closeWindow, .showNextTab, .showPreviousTab, .moveTabToOtherPane]
        #expect(commands.allSatisfy { !offered($0, by: controller) }, "One tab a side, and no native tabs.")
        #expect(offered(.newWindowForTab, by: controller))

        let second = try #require(controller.openPaneTab(at: fixture.url("b")))
        await fixture.loaded()
        let items = controller.commandItems()
        #expect(commands.allSatisfy { command in items.contains { $0.commandID == command.id } })
        let move = try #require(items.first { $0.commandID == StrataCommand.moveTabToOtherPane.id })

        // The row was made while the left side had two tabs; run after one closed, it does nothing.
        try #require(controller.closeTab(left))
        move.run()
        #expect(controller.sides[0].tabs.count == 1 && controller.sides[0].pane === second)
        #expect(controller.sides[1].tabs.count == 1)
        #expect(fixture.tree.snapshot() == Self.files)
    }
}
