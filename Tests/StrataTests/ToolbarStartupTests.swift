import AppKit
import Testing
@testable import Strata
@testable import StrataModel
@testable import StrataQueue
@testable import StrataFiles

@MainActor struct ToolbarStartupTests {
    private typealias Added = (id: String, hidden: Bool, mode: UInt)

    private final class Additions: NSObject {
        let identifier: String
        var items: [Added] = []

        init(_ identifier: String) {
            self.identifier = identifier
            super.init()
            NotificationCenter.default.addObserver(self, selector: #selector(added(_:)),
                                                   name: NSToolbar.willAddItemNotification, object: nil)
        }

        func stop() { NotificationCenter.default.removeObserver(self) }

        @objc private func added(_ note: Notification) {
            guard let toolbar = note.object as? NSToolbar, toolbar.identifier == identifier,
                  let item = note.userInfo?[NSToolbarUserInfoKey.itemKey.rawValue] as? NSToolbarItem else { return }
            items.append((item.itemIdentifier.rawValue, item.isHidden, toolbar.displayMode.rawValue))
        }
    }

    @Test(arguments: [false, true])
    func wideDualPaneSearchKeepsItsPresentationAcrossTransfers(_ customized: Bool) async throws {
        let tree = try TestTree("left/file", "right/")
        let environment = try IndependentEnvironment()
        environment.preferences.dualPaneAddressBars = true
        if customized {
            let layout: [NSToolbarItem.Identifier] = [
                .toggleSidebar, .sidebarMode, .sidebarTrackingSeparator, .back, .forward, .flexibleSpace, .pathBar,
                .flexibleSpace, BrowserToolbar.identifier(.copyToOtherPane), BrowserToolbar.identifier(.moveToOtherPane),
                BrowserToolbar.identifier(.compareWithOtherPane), BrowserToolbar.identifier(.connectToServer),
                .viewMode, .dualPane, .share, .search, .transfers, .inspectorTrackingSeparator, .toggleInspector,
            ]
            environment.preferences.toolbarItems = layout.map(\.rawValue)
        }
        let saved = environment.preferences.toolbarItems
        let owner = BrowserWindowController(location: tree.url("left"), secondPane: tree.url("right"), services: environment.services)
        let window = try #require(owner.window)
        window.setFrameAutosaveName("")
        owner.split.splitView.autosaveName = nil
        defer { window.contentViewController = nil; owner.panes.forEach { $0.stopBackgroundWork() } }
        for pane in owner.panes { await pane.browser.directoryReads.task?.value }
        window.setContentSize(NSSize(width: 2560, height: 1000))
        let toolbar = try #require(window.toolbar)
        let search = try #require(owner.toolbarItems.search)
        let transfers = try #require(toolbar.items.first { $0.itemIdentifier == .transfers })
        let queue = environment.services.transfers
        let layout = toolbar.itemIdentifiers
        if let saved {
            #expect(layout.filter { $0 != .transfers }.map(\.rawValue) == saved.filter { $0 != NSToolbarItem.Identifier.transfers.rawValue })
        }
        func searchFieldIsVisible() -> Bool {
            window.contentView?.superview?.layoutSubtreeIfNeeded()
            #expect(search.isVisible)
            return search.searchField.window === window && !search.searchField.isHiddenOrHasHiddenAncestor
        }
        func checkTransfers(visible: Bool, searchVisible: Bool) {
            NotificationCenter.default.post(name: TransferQueue.didChangeNotification, object: queue)
            #expect(searchFieldIsVisible() == searchVisible)
            #expect(transfers.isVisible == visible)
            #expect(toolbar.itemIdentifiers == layout)
        }

        let initial = searchFieldIsVisible()
        #expect(transfers.isHidden)
        let job = queue.enqueue([tree.url("left/file")], to: tree.url("right"), mode: .copy, undo: nil, conflicts: .keepBoth)
        checkTransfers(visible: true, searchVisible: initial)
        await job.finished()
        checkTransfers(visible: true, searchVisible: initial)
        queue.clearFinished()
        checkTransfers(visible: false, searchVisible: initial)
        owner.focusSearch(nil)
        #expect(searchFieldIsVisible())
        #expect(environment.preferences.toolbarItems == saved)
        withExtendedLifetime(environment) {}
        #expect(tree.snapshot() == ["left/", "left/file", "right/", "right/file"])
    }

    @Test func searchAndTransfersKeepTheirCustomOrderAwayFromTheInspectorSeparator() {
        let custom: [NSToolbarItem.Identifier] = [.search, .transfers, .share, .inspectorTrackingSeparator, .toggleInspector]
        #expect(BrowserToolbar.layout(custom.map(\.rawValue)) == custom)
    }

    @Test func openingAndNavigatingDoesNotCreateHiddenCommandOrSuggestionPanels() throws {
        let tree = try TestTree("left/", "right/")
        let environment = try IndependentEnvironment()
        func browserPanels() -> Set<NSPanel> {
            let app = Bundle(for: BrowserWindowController.self)
            return Set(NSApplication.shared.windows.compactMap { $0 as? NSPanel }.filter { Bundle(for: type(of: $0)) == app })
        }
        let existing = browserPanels()
        let owner = BrowserWindowController(location: tree.url("left"), secondPane: tree.url("right"), services: environment.services)
        owner.window?.setFrameAutosaveName("")
        owner.split.splitView.autosaveName = nil
        defer { owner.window?.contentViewController = nil; owner.panes.forEach { $0.stopBackgroundWork() } }
        owner.go(.folder(tree.root))
        #expect(browserPanels().subtracting(existing).isEmpty)
        let panel = owner.palette.panel
        #expect(browserPanels().subtracting(existing) == [panel])
        #expect(!panel.isVisible && owner.palette.panel === panel)
        withExtendedLifetime(environment) {}
        #expect(tree.snapshot() == ["left/", "right/"])
    }

    @Test(arguments: [false, true])
    func dualPaneLocationHasItsFinalVisibilityBeforeItFirstEntersTheToolbar(_ perPaneAddressBars: Bool) async throws {
        let tree = try TestTree("left/", "right/")
        let environment = try IndependentEnvironment()
        environment.preferences.dualPaneAddressBars = perPaneAddressBars
        let additions = Additions(environment.preferences.domainName + ".main")
        defer { additions.stop() }
        let owner = BrowserWindowController(location: tree.url("left"), secondPane: tree.url("right"), services: environment.services)
        owner.window?.setFrameAutosaveName("")
        owner.split.splitView.autosaveName = nil
        defer { owner.window?.contentViewController = nil; owner.panes.forEach { $0.stopBackgroundWork() } }
        for pane in owner.panes { await pane.browser.directoryReads.task?.value }
        let pathID = NSToolbarItem.Identifier.pathBar.rawValue
        let locations = additions.items.filter { $0.id == pathID }
        #expect(!locations.isEmpty)
        #expect(locations.allSatisfy { $0.hidden == perPaneAddressBars })
        #expect(owner.toolbarItems.pathBar?.isHidden == perPaneAddressBars)
        #expect(environment.preferences.toolbarItems == nil)
        withExtendedLifetime(environment) {}
        #expect(tree.snapshot() == ["left/", "right/"])
    }

    @Test func savedDisplayModePrecedesNativeItemsAndTheSavedLayoutSurvivesAttachment() async throws {
        let tree = try TestTree("left/")
        let environment = try IndependentEnvironment()
        let layout: [NSToolbarItem.Identifier] = [.toggleSidebar, .flexibleSpace, .search]
        environment.preferences.toolbarItems = layout.map(\.rawValue)
        environment.preferences.toolbarDisplayMode = Int(NSToolbar.DisplayMode.iconAndLabel.rawValue)
        let additions = Additions(environment.preferences.domainName + ".main")
        defer { additions.stop() }
        let owner = BrowserWindowController(location: tree.url("left"), services: environment.services)
        owner.window?.setFrameAutosaveName("")
        owner.split.splitView.autosaveName = nil
        defer { owner.window?.contentViewController = nil; owner.panes.forEach { $0.stopBackgroundWork() } }
        await owner.browser.directoryReads.task?.value
        let items = additions.items
        #expect(!items.isEmpty)
        #expect(items.allSatisfy { $0.mode == NSToolbar.DisplayMode.iconAndLabel.rawValue })
        #expect(owner.window?.toolbar?.itemIdentifiers == layout)
        #expect(environment.preferences.toolbarItems == layout.map(\.rawValue))
        withExtendedLifetime(environment) {}
        #expect(tree.snapshot() == ["left/"])
    }
}
