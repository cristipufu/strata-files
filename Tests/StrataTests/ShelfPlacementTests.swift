import AppKit
import Testing
@testable import Strata
@testable import StrataFiles
@testable import StrataModel
@testable import StrataQueue

/// The Shelf floats in a window of its own, or stays at the bottom of every window's sidebar.
struct ShelfPlacementTests {
    private final class Floating {
        var isVisible = false
        var window: ShelfPresenter.FloatingWindow {
            .init(isVisible: { self.isVisible }, show: { self.isVisible = true }, hide: { self.isVisible = false })
        }
    }

    private func controller(_ folder: URL, _ services: BrowserServices) -> BrowserWindowController {
        let controller = BrowserWindowController(location: folder, services: services)
        controller.window?.setFrameAutosaveName("")
        controller.split.splitView.autosaveName = nil
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        return controller
    }

    private func close(_ controllers: BrowserWindowController...) {
        for controller in controllers {
            controller.window?.contentViewController = nil
            controller.panes.forEach { $0.stopBackgroundWork() }
        }
    }

    private func sidebarShelf(_ controller: BrowserWindowController) -> SidebarShelf? {
        func find(_ view: NSView) -> SidebarShelf? {
            view as? SidebarShelf ?? view.subviews.lazy.compactMap(find).first
        }
        let footers = controller.split.splitViewItems[0].bottomAlignedAccessoryViewControllers
        return footers.lazy.compactMap { find($0.view) }.first
    }

    @Test func theShelfFloatsUntilItsMovedToEveryWindowsSidebar() throws {
        let tree = try TestTree("a/", "b/"), environment = try IndependentEnvironment()
        let other = try IndependentEnvironment()
        let first = controller(tree.url("a"), environment.services), second = controller(tree.url("b"), environment.services)
        let unrelated = controller(tree.url("a"), other.services)
        defer { close(first, second, unrelated) }
        let floating = Floating(), presenter = ShelfPresenter(services: environment.services, floating: floating.window, frontWindow: { first })

        presenter.toggle()
        #expect(floating.isVisible && presenter.isShown)
        #expect(sidebarShelf(first) == nil && sidebarShelf(second) == nil)

        presenter.move(toSidebar: true)
        #expect(!floating.isVisible)
        #expect(sidebarShelf(first) != nil && sidebarShelf(second) != nil && sidebarShelf(unrelated) == nil)

        // A window opened later has it too: the choice is saved.
        let later = controller(tree.url("b"), environment.services)
        defer { close(later) }
        #expect(sidebarShelf(later) != nil)

        presenter.move(toSidebar: false)
        #expect(floating.isVisible)
        #expect(sidebarShelf(first) == nil && sidebarShelf(second) == nil && sidebarShelf(later) == nil)
        withExtendedLifetime((tree, environment, other)) {}
    }

    @Test func theShelfCommandHidesTheSidebarsShelfAndOpensAHiddenSidebar() throws {
        let tree = try TestTree("a/"), environment = try IndependentEnvironment()
        let owner = controller(tree.url("a"), environment.services)
        defer { close(owner) }
        let floating = Floating()
        let presenter = ShelfPresenter(services: environment.services, floating: floating.window, frontWindow: { owner })
        presenter.move(toSidebar: true)
        #expect(presenter.isShown)

        presenter.toggle()
        #expect(!presenter.isShown && sidebarShelf(owner) == nil)
        presenter.toggle()
        #expect(presenter.isShown && sidebarShelf(owner) != nil)

        // Out of sight with its sidebar: the command brings both back instead of turning the Shelf off.
        owner.split.splitViewItems[0].isCollapsed = true
        #expect(!presenter.isShown)
        presenter.toggle()
        #expect(environment.preferences.showsSidebarShelf && owner.split.isSidebarShown)
        #expect(!floating.isVisible)
        withExtendedLifetime((tree, environment)) {}
    }

    @Test func everyPlaceShowsTheSameFiles() async throws {
        let tree = try TestTree("a/", "one.txt", "two.txt"), environment = try IndependentEnvironment()
        environment.preferences.shelfInSidebar = true
        let first = controller(tree.url("a"), environment.services), second = controller(tree.url("a"), environment.services)
        defer { close(first, second) }
        let wells = try [first, second].map { try #require(sidebarShelf($0)).well }
        #expect(wells.allSatisfy { $0.actions.isHidden })
        wells[0].shelf.add([tree.url("one.txt"), tree.url("two.txt")])
        await environment.services.shelf.checking?.value
        #expect(wells.allSatisfy { $0.pasteboardWriters().count == 2 && !$0.actions.isHidden })
        wells[1].shelf.clear()
        #expect(wells.allSatisfy { $0.pasteboardWriters().isEmpty && $0.actions.isHidden })
        #expect(tree.snapshot() == ["a/", "one.txt", "two.txt"])
    }

    @Test func theSidebarsShelfCollapsesToItsTitleInEveryWindowAndStaysSo() async throws {
        let tree = try TestTree("a/", "one.txt", "two.txt"), environment = try IndependentEnvironment()
        environment.preferences.shelfInSidebar = true
        let first = controller(tree.url("a"), environment.services), second = controller(tree.url("a"), environment.services)
        defer { close(first, second) }
        let shelves = try [first, second].map { try #require(sidebarShelf($0)) }
        environment.services.shelf.add([tree.url("one.txt")])
        await environment.services.shelf.checking?.value
        #expect(shelves.allSatisfy { !$0.well.isHidden && !$0.well.actions.isHidden && $0.count.isHidden })

        shelves[0].collapseButton.performClick(nil)
        #expect(shelves.allSatisfy { $0.well.isHidden && $0.well.actions.isHidden && $0.well.clearButton.isHidden })
        // Files added meanwhile are counted, and leave it collapsed.
        environment.services.shelf.add([tree.url("two.txt")])
        await environment.services.shelf.checking?.value
        #expect(shelves.allSatisfy { $0.well.isHidden && $0.well.actions.isHidden && !$0.count.isHidden && $0.count.stringValue == "2" })
        let later = controller(tree.url("a"), environment.services)
        defer { close(later) }
        #expect(try #require(sidebarShelf(later)).well.isHidden)

        shelves[1].collapseButton.performClick(nil)
        #expect(shelves.allSatisfy { !$0.well.isHidden && !$0.well.actions.isHidden && $0.count.isHidden })
        #expect(tree.snapshot() == ["a/", "one.txt", "two.txt"])
    }

    @Test func onlyADragTheShelfCanTakeOpensItWhileCollapsed() async throws {
        let tree = try TestTree("a/", "one.txt"), environment = try IndependentEnvironment()
        environment.preferences.shelfInSidebar = true
        environment.preferences.sidebarShelfCollapsed = true
        let owner = controller(tree.url("a"), environment.services)
        defer { close(owner) }
        let shelf = try #require(sidebarShelf(owner)), file = tree.url("one.txt")

        let ownFiles = FileDrag(file)
        ownFiles.draggingSource = shelf.well
        #expect(shelf.draggingEntered(ownFiles) == [])
        #expect(shelf.draggingEntered(FileDrag([file], offering: .move)) == [])
        #expect(shelf.well.isHidden && environment.preferences.sidebarShelfCollapsed)

        let drag = FileDrag([file], offering: [.copy, .move])
        #expect(shelf.draggingEntered(drag) == .copy)
        #expect(!shelf.well.isHidden && !environment.preferences.sidebarShelfCollapsed)
        #expect(shelf.performDragOperation(drag))
        await environment.services.shelf.checking?.value
        #expect(environment.services.shelf.items.map(\.lastPathComponent) == ["one.txt"])
        #expect(tree.snapshot() == ["a/", "one.txt"])
    }

    @Test func theControlsBesideTheTitleShowWithTheKeyboardOnThem() throws {
        let tree = try TestTree("a/"), environment = try IndependentEnvironment()
        environment.preferences.shelfInSidebar = true
        let owner = controller(tree.url("a"), environment.services)
        defer { close(owner) }
        let button = try #require(sidebarShelf(owner)).collapseButton
        #expect(button.alphaValue == 0)
        owner.window?.makeFirstResponder(button)
        #expect(button.alphaValue == 1)
        owner.window?.makeFirstResponder(nil)
        #expect(button.alphaValue == 0)
        withExtendedLifetime((tree, environment)) {}
    }

    @Test func theSidebarsShelfMovesItsFilesIntoItsOwnWindowsFolder() async throws {
        let tree = try TestTree("from/a.txt", "from/ab.txt", "left/", "right/stays.txt")
        let environment = try IndependentEnvironment(), services = environment.services
        services.preferences.shelfInSidebar = true
        let left = controller(tree.url("left"), services), right = controller(tree.url("right"), services)
        defer { close(left, right) }
        for pane in left.panes + right.panes { await pane.browser.directoryReads.task?.value }
        // One is in the folder already, so it isn't moved.
        services.shelf.add([tree.url("from/a.txt"), tree.url("right/stays.txt")])
        await services.shelf.checking?.value
        try #require(sidebarShelf(right)).well.transfer(move: true)
        for job in services.transfers.jobs { await job.finished() }
        await services.shelf.checking?.value
        #expect(tree.snapshot() == ["from/", "from/ab.txt", "left/", "right/", "right/a.txt", "right/stays.txt"])
        #expect(services.shelf.items == [tree.url("right/stays.txt")])
    }
}
