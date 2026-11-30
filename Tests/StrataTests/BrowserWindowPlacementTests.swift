import AppKit
import Testing
@testable import Strata
@testable import StrataModel
@testable import StrataSupport

@MainActor struct BrowserWindowPlacementTests {
    private final class ObservedWindow: NSWindow {
        private(set) weak var requestedGroup: NSWindowTabGroup?

        override var tabGroup: NSWindowTabGroup? {
            let group = super.tabGroup
            requestedGroup = group
            return group
        }
    }

    @Test func separateWindowsEstablishTheirOwnNativeGroupsBeforePresentation() throws {
        _ = NSApplication.shared
        func window() -> ObservedWindow {
            ObservedWindow(contentRect: .zero, styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        }
        let first = window(), second = window(), automatic = window()
        var groupsAtPresentation: [NSWindowTabGroup?] = []
        let show: (NSWindow) -> Void = { groupsAtPresentation.append(($0 as? ObservedWindow)?.requestedGroup) }

        BrowserWindows.InitialGrouping.separate.present(first, using: show)
        BrowserWindows.InitialGrouping.separate.present(second, using: show)
        BrowserWindows.InitialGrouping.systemPreference.present(automatic, using: show)

        try #require(groupsAtPresentation.count == 3)
        let left = try #require(groupsAtPresentation[0]), right = try #require(groupsAtPresentation[1])
        #expect(left !== right && left.windows == [first] && right.windows == [second])
        #expect(groupsAtPresentation[2] == nil)
        #expect(!first.isVisible && !second.isVisible && !automatic.isVisible)
    }

    @Test func newWindowCommandsAndTabsUseTheirOriginatingBrowsers() throws {
        let tree = try TestTree("first/", "second/")
        weak var app: AppDelegate?
        var shown: [NSWindow] = []
        var initialGroups: [BrowserWindows.InitialGrouping] = []
        var windows = BrowserWindows.headless
        windows.controllers = { shown.compactMap { $0.windowController as? BrowserWindowController } }
        windows.show = { shown.append($0) }
        windows.showNewWindow = { window, grouping in
            initialGroups.append(grouping)
            grouping.present(window) { shown.append($0) }
        }
        windows.present = { folder, second, placement, frame in
            app?.openBrowser(at: folder, secondPane: second, placement: placement, frame: frame)
        }
        let environment = try PreviewEnvironment(tree, reader: DirectoryReader { _, _, _ in [] }, windows: windows)
        let delegate = AppDelegate(browserServices: environment.services)
        app = delegate
        defer {
            for controller in windows.controllers() where !controller.isClosed { controller.close() }
            shown.removeAll()
        }
        environment.preferences.reopenWindows = false
        environment.preferences.newWindowLocation = .custom
        environment.preferences.customWindowFolder = tree.url("first")
        let commands = MainMenu.build().items.compactMap(\.submenu).flatMap(\.items)
        let newWindow = try #require(commands.first { $0.action == #selector(AppDelegate.newWindow(_:)) })
        try #require(newWindow.keyEquivalent == "n" && newWindow.keyEquivalentModifierMask == .command)
        try #require(NSApp.sendAction(#selector(AppDelegate.newWindow(_:)), to: delegate, from: newWindow))
        environment.preferences.customWindowFolder = tree.url("second")
        delegate.newWindow(nil)

        let roots = windows.controllers()
        try #require(roots.count == 2)
        let first = roots[0], second = roots[1]
        let left = try #require(first.window), right = try #require(second.window)
        #expect(left.tabGroup?.windows == [left] && right.tabGroup?.windows == [right])
        first.newWindowForTab(nil)
        second.newWindowForTab(nil)
        let presented = windows.controllers()
        try #require(presented.count == 4)
        #expect(windows.tabs(left) == [first, presented[2]])
        #expect(windows.tabs(right) == [second, presented[3]])
        #expect(first.location.path == tree.url("first").lexicallyStandardized.path)
        #expect(second.location.path == tree.url("second").lexicallyStandardized.path)
        #expect(presented[2].location == first.location && presented[3].location == second.location)
        let peer = try PreviewEnvironment(tree, windows: windows)
        let peerWindow = delegate.openWindow(at: tree.root, services: peer.services)
        #expect(peerWindow.window?.tabbingIdentifier != left.tabbingIdentifier)
        let external = delegate.openExternalFolder(tree.root, selecting: nil)
        #expect(initialGroups == [.separate, .separate, .separate, .systemPreference])
        #expect(external.services === first.services && external.window?.tabbingIdentifier == left.tabbingIdentifier)
        #expect(shown.allSatisfy { !$0.isVisible })

        first.close()
        let count = shown.count
        #expect(delegate.openTab(at: tree.root, in: first) == nil)
        #expect(shown.count == count)
    }
}
