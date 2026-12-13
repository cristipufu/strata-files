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

    private static let leading: [NSToolbarItem.Identifier] = [
        .toggleSidebar, .sidebarMode, .sidebarTrackingSeparator, .back, .forward, .flexibleSpace, .pathBar, .flexibleSpace,
        .viewMode, .dualPane, .share,
    ]
    /// A saved layout's end, and how the window shows it: nil for no saved layout.
    private static let savedEnds: [(saved: [NSToolbarItem.Identifier]?, shown: [NSToolbarItem.Identifier])] = [
        (nil, [.transfers, .search, .inspectorTrackingSeparator, .toggleInspector]),
        ([.search, .transfers, .inspectorTrackingSeparator, .toggleInspector], [.transfers, .search, .inspectorTrackingSeparator, .toggleInspector]),
        ([.search, .transfers], [.transfers, .search]),
        ([.search, .transfers, .space, .inspectorTrackingSeparator, .toggleInspector], [.search, .transfers, .space, .inspectorTrackingSeparator, .toggleInspector]),
        ([.search, .transfers, .toggleInspector], [.search, .transfers, .toggleInspector]),
    ]

    @Test(arguments: 0..<5)
    func searchKeepsItsPresentationAcrossTransfersWhileTheSidebarSwitchOverflows(_ index: Int) async throws {
        let tree = try TestTree("left/file", "right/")
        let environment = try IndependentEnvironment()
        let preferences = environment.preferences
        preferences.dualPaneAddressBars = true
        let (savedEnd, shownEnd) = Self.savedEnds[index]
        preferences.toolbarItems = savedEnd.map { (Self.leading + $0).map(\.rawValue) }
        let shown = Self.leading + shownEnd
        let owner = BrowserWindowController(location: tree.url("left"), secondPane: tree.url("right"), services: environment.services)
        let window = try #require(owner.window)
        window.setFrameAutosaveName("")
        owner.split.splitView.autosaveName = nil
        defer { window.contentViewController = nil; owner.panes.forEach { $0.stopBackgroundWork() } }
        for pane in owner.panes { await pane.browser.directoryReads.task?.value }
        window.setContentSize(NSSize(width: 2560, height: 1000))
        owner.split.splitView.setPosition(180, ofDividerAt: 0)
        window.contentView?.superview?.layoutSubtreeIfNeeded()
        let toolbar = try #require(window.toolbar)
        let search = try #require(owner.toolbarItems.search)
        let transfers = try #require(toolbar.items.first { $0.itemIdentifier == .transfers })
        let sidebarMode = try #require(toolbar.items.first { $0.itemIdentifier == .sidebarMode })
        // AppKit changes Search only while something waits in the overflow menu: here the sidebar's own switch.
        try #require(!sidebarMode.isVisible)
        let queue = environment.services.transfers
        #expect(toolbar.itemIdentifiers == shown)
        #expect(preferences.toolbarItems == savedEnd.map { _ in shown.map(\.rawValue) })
        #expect(preferences.toolbarTransfersMovedBeforeSearch)
        func searchFieldIsVisible() -> Bool {
            window.contentView?.superview?.layoutSubtreeIfNeeded()
            #expect(search.isVisible)
            return search.searchField.window === window && !search.searchField.isHiddenOrHasHiddenAncestor
        }
        func checkTransfers(visible: Bool, searchVisible: Bool) {
            NotificationCenter.default.post(name: TransferQueue.didChangeNotification, object: queue)
            #expect(searchFieldIsVisible() == searchVisible)
            #expect(transfers.isVisible == visible)
            #expect(toolbar.itemIdentifiers == shown)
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
        withExtendedLifetime(environment) {}
        #expect(tree.snapshot() == ["left/", "left/file", "right/", "right/file"])
    }

    @Test func onlySearchFollowedByTransfersAtTheEndOfItsPartMoves() {
        let ends: [[NSToolbarItem.Identifier]] = [
            [.share, .search, .transfers, .inspectorTrackingSeparator, .toggleInspector],
            [.share, .search, .transfers],
        ]
        for ids in ends {
            var moved = ids
            moved.swapAt(1, 2)
            #expect(BrowserToolbar.movingTransfersBeforeSearch(ids) == moved)
        }
        let others: [[NSToolbarItem.Identifier]] = [
            [.share, .transfers, .search, .inspectorTrackingSeparator, .toggleInspector],
            [.share, .search, .transfers, .space, .inspectorTrackingSeparator, .toggleInspector],
            [.share, .search, .transfers, .toggleInspector],
            [.search, .share, .transfers, .inspectorTrackingSeparator, .toggleInspector],
            [.share, .search, .inspectorTrackingSeparator, .toggleInspector, .transfers],
            [.share, .search, .space, .transfers, .inspectorTrackingSeparator, .toggleInspector],
            [.share, .transfers],
            [],
        ]
        for ids in others { #expect(BrowserToolbar.movingTransfersBeforeSearch(ids) == nil) }
    }

    @Test func aSavedLayoutMovesOnceAndKeepsTheUsersLaterChoice() throws {
        let old = ["share", "search", "transfers", "NSToolbarInspectorTrackingSeparatorItemIdentifier", "retiredItem"]
        let moved = ["share", "transfers", "search", "NSToolbarInspectorTrackingSeparatorItemIdentifier", "retiredItem"]
        let preferences = try Prefs.isolated()
        preferences.toolbarItems = old
        BrowserToolbar.moveTransfersBeforeSearchOnce(in: preferences)
        #expect(preferences.toolbarItems == moved)
        preferences.toolbarItems = old
        BrowserToolbar.moveTransfersBeforeSearchOnce(in: preferences)
        #expect(preferences.toolbarItems == old)

        let unreadable = try Prefs.isolated(), unsaved = try Prefs.isolated()
        unreadable.toolbarItems = ["retiredItem"]
        BrowserToolbar.moveTransfersBeforeSearchOnce(in: unreadable)
        BrowserToolbar.moveTransfersBeforeSearchOnce(in: unsaved)
        #expect(unreadable.toolbarItems == ["retiredItem"])
        #expect(unsaved.toolbarItems == nil)
        #expect(unreadable.toolbarTransfersMovedBeforeSearch && unsaved.toolbarTransfersMovedBeforeSearch)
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
