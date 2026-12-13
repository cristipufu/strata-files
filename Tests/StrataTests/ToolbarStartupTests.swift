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
    private static let extraCommands = [StrataCommand.copyToOtherPane, .moveToOtherPane, .compareWithOtherPane, .connectToServer]
        .map { BrowserToolbar.identifier($0) }

    /// Saved layout endings before and after the one-time move. Nil starts with a fresh toolbar.
    private static let savedEnds: [(saved: [NSToolbarItem.Identifier]?, expected: [NSToolbarItem.Identifier])] = [
        (nil, [.transfers, .search, .inspectorTrackingSeparator, .toggleInspector]),
        ([.search, .transfers, .inspectorTrackingSeparator, .toggleInspector], [.transfers, .search, .inspectorTrackingSeparator, .toggleInspector]),
        ([.search, .transfers], [.transfers, .search]),
        ([.search, .init("retired"), .transfers, .share], [.transfers, .init("retired"), .search, .share]),
        ([.search, .pathBar, .transfers], [.transfers, .pathBar, .search]),
        ([.search, .search, .pathBar, .transfers], [.transfers, .transfers, .pathBar, .search]),
        ([.search, .transfers, .pathBar, .inspectorTrackingSeparator], [.transfers, .search, .pathBar, .inspectorTrackingSeparator]),
        ([.search, .transfers, .space, .inspectorTrackingSeparator, .toggleInspector], [.search, .transfers, .space, .inspectorTrackingSeparator, .toggleInspector]),
        ([.search, .transfers, .toggleInspector], [.search, .transfers, .toggleInspector]),
    ]

    @Test(arguments: await savedEnds)
    func searchKeepsItsPresentationAcrossTransfersWhileTheSidebarSwitchOverflows(
        _ savedEnd: [NSToolbarItem.Identifier]?, _ expectedEnd: [NSToolbarItem.Identifier]
    ) async throws {
        let tree = try TestTree("left/file", "right/")
        let environment = try IndependentEnvironment()
        let preferences = environment.preferences
        preferences.dualPaneAddressBars = true
        var leading = Self.leading.filter { $0 != .pathBar || !expectedEnd.contains(.pathBar) }
        if savedEnd != nil { leading += Self.extraCommands }
        preferences.toolbarItems = savedEnd.map { (leading + $0).map(\.rawValue) }
        let expected = (leading + expectedEnd).map(\.rawValue)
        let expectedSaved = savedEnd.map { _ in expected }
        let shown = try #require(BrowserToolbar.layout(expected))
        let owner = BrowserWindowController(location: tree.url("left"), secondPane: tree.url("right"), services: environment.services)
        let window = try #require(owner.window)
        window.setFrameAutosaveName("")
        owner.split.splitView.autosaveName = nil
        defer { window.contentViewController = nil; owner.panes.forEach { $0.stopBackgroundWork() } }
        for pane in owner.panes { await pane.browser.directoryReads.task?.value }
        window.setContentSize(NSSize(width: 2560, height: 1000))
        owner.split.splitView.setPosition(180, ofDividerAt: 0)
        let source = owner.panes[0].browser
        window.makeFirstResponder(source.focusView)
        source.select([tree.url("left/file")], scroll: false)
        window.contentView?.superview?.layoutSubtreeIfNeeded()
        let toolbar = try #require(window.toolbar)
        let search = try #require(owner.toolbarItems.search)
        let transfers = try #require(toolbar.items.first { $0.itemIdentifier == .transfers })
        let sidebarMode = try #require(toolbar.items.first { $0.itemIdentifier == .sidebarMode })
        // AppKit changes Search only while something waits in the overflow menu: here the sidebar's own switch.
        try #require(!sidebarMode.isVisible)
        #expect(toolbar.itemIdentifiers == shown)
        #expect(preferences.toolbarItems == expectedSaved)
        #expect(preferences.toolbarTransfersMovedBeforeSearch)
        func searchFieldIsVisible() -> Bool {
            window.contentView?.superview?.layoutSubtreeIfNeeded()
            #expect(search.isVisible)
            return search.searchField.window === window && !search.searchField.isHiddenOrHasHiddenAncestor
        }
        let initial = searchFieldIsVisible()
        func checkTransfers(hidden: Bool) {
            #expect(searchFieldIsVisible() == initial)
            // On macOS 27 a hidden item can still report isVisible after clearing the queue.
            #expect(transfers.isHidden == hidden)
            if !hidden { #expect(transfers.isVisible) }
            #expect(toolbar.itemIdentifiers == shown)
        }

        #expect(transfers.isHidden)
        try await copyToOtherPane(in: owner) { checkTransfers(hidden: false) }
        checkTransfers(hidden: false)
        let queue = environment.services.transfers
        queue.clearFinished()
        await deliverQueueChanges()
        #expect(queue.jobs.isEmpty)
        checkTransfers(hidden: true)
        owner.focusSearch(nil)
        #expect(searchFieldIsVisible())
        preferences.dualPaneAddressBars = false
        #expect(owner.toolbarItems.pathBar?.isHidden == false)
        #expect(toolbar.itemIdentifiers == shown)
        #expect(preferences.toolbarItems == expectedSaved)
        withExtendedLifetime(environment) {}
        #expect(tree.snapshot() == ["left/", "left/file", "right/", "right/file"])
    }

    private func copyToOtherPane(in owner: BrowserWindowController, whileActive: @escaping () -> Void) async throws {
        let queue = owner.services.transfers
        var sawActiveCopy = false
        let previous = queue.onChange
        defer { queue.onChange = previous }
        queue.onChange = { [weak queue] in
            previous?()
            guard !sawActiveCopy, queue?.hasActiveJobs == true else { return }
            sawActiveCopy = true
            whileActive()
        }
        owner.copyToOtherPane(nil)
        let job = try #require(queue.jobs.first as? TransferJob)
        await job.finished()
        await deliverQueueChanges()
        #expect(sawActiveCopy)
        #expect(job.state == .finished)
    }

    /// The queue coalesces changes on the main queue. Drain each phase before starting the next one.
    private func deliverQueueChanges() async {
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
    }

    @Test func onlySearchFollowedByTransfersAtTheEndOfItsPartMoves() {
        let ends: [[NSToolbarItem.Identifier]] = [
            [.share, .search, .transfers, .inspectorTrackingSeparator, .toggleInspector],
            [.share, .search, .transfers],
        ]
        for ids in ends {
            var moved = ids
            moved.swapAt(1, 2)
            #expect(BrowserToolbar.movingTransfersBeforeSearch(ids.map(\.rawValue), dualPaneAddressBars: false) == moved.map(\.rawValue))
        }
        let others: [[NSToolbarItem.Identifier]] = [
            [.share, .transfers, .search, .inspectorTrackingSeparator, .toggleInspector],
            [.share, .search, .transfers, .space, .inspectorTrackingSeparator, .toggleInspector],
            [.share, .search, .transfers, .toggleInspector],
            [.search, .share, .transfers, .inspectorTrackingSeparator, .toggleInspector],
            [.share, .search, .inspectorTrackingSeparator, .toggleInspector, .transfers],
            [.share, .search, .space, .transfers, .inspectorTrackingSeparator, .toggleInspector],
            [.search, .transfers, .flexibleSpace],
            [.search, .pathBar, .transfers],
            [.search, .transfers, .pathBar],
            [.transfers, .search, .transfers],
            [.share, .transfers],
            [],
        ]
        for ids in others {
            #expect(BrowserToolbar.movingTransfersBeforeSearch(ids.map(\.rawValue), dualPaneAddressBars: false) == nil)
        }
    }

    @Test func migrationUsesTheRestoredControlsAndPreservesEveryOtherSavedSlot() throws {
        let separator = NSToolbarItem.Identifier.inspectorTrackingSeparator.rawValue
        let space = NSToolbarItem.Identifier.flexibleSpace.rawValue
        let saved = [space, space, "share", "search", "retired", "transfers", "share", "newer", separator, "more"]
        let moved = [space, space, "share", "transfers", "retired", "search", "share", "newer", separator, "more"]
        let preferences = try Prefs.isolated()
        preferences.toolbarItems = saved
        BrowserToolbar.moveTransfersBeforeSearchOnce(in: preferences)
        #expect(preferences.toolbarItems == moved)
        #expect(BrowserToolbar.layout(preferences.toolbarItems) == [.flexibleSpace, .flexibleSpace, .share, .transfers, .search, .inspectorTrackingSeparator])
        #expect(preferences.toolbarTransfersMovedBeforeSearch)

        let oversized = Array(repeating: space, count: 63) + ["search", "transfers"]
        #expect(BrowserToolbar.movingTransfersBeforeSearch(oversized, dualPaneAddressBars: true) == nil)
    }

    @Test func duplicateSearchCannotDisplaceLocationWhenThePathBarReturns() throws {
        let saved = ["search", "search", "pathBar", "transfers"]
        let moved = try #require(BrowserToolbar.movingTransfersBeforeSearch(saved, dualPaneAddressBars: true))
        #expect(BrowserToolbar.layout(moved) == [.transfers, .pathBar, .search])
        #expect(BrowserToolbar.movingTransfersBeforeSearch(moved, dualPaneAddressBars: true) == nil)
    }

    @Test func aSavedLayoutMovesOnceAndKeepsTheUsersLaterChoice() throws {
        let old = ["share", "search", "transfers", "NSToolbarInspectorTrackingSeparatorItemIdentifier", "retiredItem"]
        let moved = ["share", "transfers", "search", "NSToolbarInspectorTrackingSeparatorItemIdentifier", "retiredItem"]
        let preferences = try Prefs.isolated()
        preferences.toolbarItems = old
        BrowserToolbar.moveTransfersBeforeSearchOnce(in: preferences)
        #expect(preferences.toolbarItems == moved)
        preferences.toolbarItems = old
        let defaults = try #require(UserDefaults(suiteName: preferences.domainName))
        let reopened = Prefs(defaults: defaults, domainName: preferences.domainName)
        BrowserToolbar.moveTransfersBeforeSearchOnce(in: reopened)
        #expect(reopened.toolbarItems == old)
        withExtendedLifetime(preferences) {}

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
