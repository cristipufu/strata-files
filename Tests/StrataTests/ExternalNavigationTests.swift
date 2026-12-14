import AppKit
import Testing
@testable import Strata
@testable import StrataModel
@testable import StrataSupport

@MainActor struct ExternalNavigationTests {
    @Test(arguments: [BrowserViewMode.list, .grid, .columns, .gallery, .treemap])
    func revealPrefersTheSideAlreadyShowingTheFolderAndSelectsAllSiblings(_ mode: BrowserViewMode) async throws {
        let fixture = try NavigationFixture()
        defer { fixture.close() }
        let tree = fixture.tree
        let window = fixture.delegate.openWindow(at: tree.url("last"), secondPane: tree.url("one"))
        await fixture.settle()
        let left = window.panes[0], right = window.panes[1]
        window.activate(left)
        right.browser.setMode(mode, remember: false)
        let first = tree.url("one/file.txt"), second = tree.url("one/second.txt")

        await fixture.delegate.revealInStrata([second, first, second]).value
        await fixture.settle()

        #expect(window.pane === right)
        #expect(left.location.path == tree.url("last").lexicallyStandardized.path)
        #expect(left.history.back.isEmpty && right.history.back.isEmpty)
        #expect(Set(right.browser.selectedURLs.map(\.lastPathComponent)) == ["file.txt", "second.txt"])
        #expect(fixture.windows.shown.count == 1 && fixture.windows.shown.first === window.window)
        #expect(fixture.windows.activations == 1)
        #expect(fixture.tree.snapshot() == fixture.before)
    }

    @Test func openKeepsTabsGroupsByFirstAppearanceAndBackReturnsToTheOriginalFolder() async throws {
        let fixture = try NavigationFixture()
        defer { fixture.close() }
        let tree = fixture.tree
        let window = fixture.delegate.openWindow(at: tree.url("last"), secondPane: tree.url("other"))
        let hidden = window.panes[0]
        let origin = try #require(window.openPaneTab(at: tree.url("one/two"), inSide: 0))
        await fixture.settle()
        let first = tree.url("other/note.txt"), second = tree.url("one/second.txt")
        let requested = [first, second, tree.url("one"), tree.url("one/file.txt"), second]

        await fixture.delegate.openFiles(requested).value
        await fixture.settle()

        try #require(fixture.controllers.count == 2)
        #expect(fixture.windows.grouping == [.separate, .systemPreference])
        #expect(window.pane === origin && window.sides[0].tabs.count == 2)
        #expect(hidden.location.path == tree.url("last").lexicallyStandardized.path)
        #expect(origin.location.path == tree.url("other").lexicallyStandardized.path)
        #expect(origin.browser.selectedURLs.map(\.lastPathComponent) == ["note.txt"])
        #expect(window.panes[1].browser.selectedURLs.isEmpty)
        let extra = fixture.controllers[1]
        #expect(extra.isDualPane)
        #expect(Set(extra.panes[0].browser.selectedURLs.map(\.lastPathComponent)) == ["file.txt", "second.txt"])
        #expect(window.navigateHistory(.back, in: origin))
        #expect(origin.location.path == tree.url("one/two").lexicallyStandardized.path)
        #expect(fixture.tree.snapshot() == fixture.before)
    }

    @Test func revealUsesAnExistingWindowEvenWhenAnotherWindowIsInFront() async throws {
        let fixture = try NavigationFixture()
        defer { fixture.close() }
        let tree = fixture.tree
        let front = fixture.delegate.openWindow(at: tree.url("last"))
        let match = fixture.delegate.openWindow(at: tree.url("one"))
        await fixture.settle()
        match.browser.setFilter("second")
        await fixture.delegate.revealInStrata([tree.url("one/file.txt")]).value
        await fixture.settle()

        #expect(fixture.windows.shown.last === match.window)
        #expect(match.browser.filter.isEmpty)
        #expect(match.browser.selectedURLs.map(\.lastPathComponent) == ["file.txt"])
        #expect(front.location.path == tree.url("last").lexicallyStandardized.path)
        #expect(fixture.controllers.count == 2)
    }

    @Test func emptyRequestsDoNotOpenOrActivateAnything() async throws {
        let fixture = try NavigationFixture()
        defer { fixture.close() }
        await fixture.delegate.openFiles([]).value
        await fixture.delegate.revealInStrata([]).value
        #expect(fixture.controllers.isEmpty && fixture.windows.shown.isEmpty)
        #expect(fixture.windows.activations == 0)
    }
    @Test func aRevealIntoADeeperColumnPreservesItsRootAndSelectsInsideTheColumn() async throws {
        let fixture = try NavigationFixture()
        defer { fixture.close() }
        let tree = fixture.tree
        let window = fixture.delegate.openWindow(at: tree.url("one"))
        await fixture.settle()
        let root = window.location
        window.browser.setMode(.columns, remember: false)
        window.browser.select([tree.url("one/two")])
        let columns = fixture.columns(in: window.browser)
        try #require(columns.count == 2)
        await columns[1].directoryReads.task?.value
        try #require(window.browser.displayedDirectory?.lexicallyStandardized.path == tree.url("one/two").lexicallyStandardized.path)

        await fixture.delegate.revealInStrata([tree.url("one/two/nested.txt")]).value
        await columns[1].directoryReads.task?.value

        #expect(window.location == root && window.pane.history.back.isEmpty)
        #expect(window.browser.selectedURLs.map(\.lastPathComponent) == ["nested.txt"])
        #expect(fixture.controllers.count == 1)
    }

    @Test func revealingAFolderSelectsItAndOpeningItEntersIt() async throws {
        let fixture = try NavigationFixture()
        defer { fixture.close() }
        let tree = fixture.tree
        let folder = tree.url("one/two")
        await fixture.delegate.revealInStrata([folder]).value
        await fixture.settle()
        let owner = try #require(fixture.controllers.first)
        #expect(owner.location.path == tree.url("one").lexicallyStandardized.path)
        #expect(owner.browser.selectedURLs.map(\.lastPathComponent) == ["two"])

        await fixture.delegate.openFiles([folder]).value
        await fixture.settle()

        #expect(fixture.controllers.count == 1)
        #expect(owner.location.path == folder.lexicallyStandardized.path)
        #expect(owner.pane.history.back.count == 1)
    }

    @Test func theOrderOfARevealComesFromTheRequestAndBothSidesCanAlreadyMatch() async throws {
        let fixture = try NavigationFixture()
        defer { fixture.close() }
        let tree = fixture.tree
        let window = fixture.delegate.openWindow(at: tree.url("one"), secondPane: tree.url("other"))
        await fixture.settle()
        window.activate(window.panes[0])
        await fixture.delegate.revealInStrata([tree.url("other/note.txt"), tree.url("one/file.txt")]).value
        await fixture.settle()

        #expect(fixture.controllers.count == 1 && window.pane === window.panes[1])
        #expect(window.panes[0].browser.selectedURLs.map(\.lastPathComponent) == ["file.txt"])
        #expect(window.panes[1].browser.selectedURLs.map(\.lastPathComponent) == ["note.txt"])
        #expect(window.panes.allSatisfy { $0.history.back.isEmpty })
    }

    @Test func aStrataLinkAndAFileInOneEventShareTheirParentAndSelection() async throws {
        let fixture = try NavigationFixture()
        defer { fixture.close() }
        let tree = fixture.tree
        let window = fixture.delegate.openWindow(at: tree.url("last"))
        var link = URLComponents()
        link.scheme = "stratafiles"
        link.host = "open"
        link.queryItems = [URLQueryItem(name: "path", value: tree.url("one/file.txt").path)]
        fixture.delegate.application(NSApp, open: [try #require(link.url), tree.url("one/second.txt")])
        await window.pane.opening.task?.value
        await fixture.settle()
        #expect(fixture.controllers.count == 1)
        #expect(Set(window.browser.selectedURLs.map(\.lastPathComponent)) == ["file.txt", "second.txt"])
        #expect(fixture.windows.activations == 1)
    }

    @Test func linksForOtherAppsCannotNavigateOrChangeTheSelection() async throws {
        let fixture = try NavigationFixture()
        defer { fixture.close() }
        let tree = fixture.tree
        let window = fixture.delegate.openWindow(at: tree.url("last"))
        await fixture.settle()
        var link = URLComponents()
        link.scheme = "strata"
        link.host = "open"
        link.queryItems = [URLQueryItem(name: "path", value: tree.url("one/file.txt").path)]
        let old = try #require(link.url)
        #expect(StrataLink.files(in: old).isEmpty)
        link.host = "recents"
        fixture.delegate.application(NSApp, open: [old, try #require(link.url)])
        await fixture.settle()
        #expect(fixture.windows.activations == 0)
        #expect(window.pane.location.path == tree.url("last").lexicallyStandardized.path)

        fixture.delegate.application(NSApp, open: [old, tree.url("one/second.txt")])
        await window.pane.opening.task?.value
        await fixture.settle()
        #expect(window.browser.selectedURLs.map(\.lastPathComponent) == ["second.txt"])
        #expect(fixture.tree.snapshot() == fixture.before)
    }

    @Test func commandLineLinksPreserveSearchScopeAndWorkspaceNames() throws {
        let name = "Photos #2 + 日本語 & 50%"
        let scope = URL(filePath: "/tmp/\(name)", directoryHint: .isDirectory)
        let search = try #require(StrataLink.search(name, in: scope))
        let global = try #require(StrataLink.search(name, in: nil))
        let workspace = try #require(StrataLink.workspace(named: name))
        for link in [search, global, workspace] {
            #expect(link.scheme == "stratafiles" && StrataLink.accepts(link))
            #expect(StrataLink.files(in: link).isEmpty)
        }
        #expect(search.host == "search" && global.host == "search" && workspace.host == "workspace")
        let query = URLQueryItem(name: "q", value: name)
        #expect(URLComponents(url: global, resolvingAgainstBaseURL: false)?.queryItems == [query])
        #expect(URLComponents(url: search, resolvingAgainstBaseURL: false)?.queryItems == [
            query, URLQueryItem(name: "in", value: scope.path)
        ])
        #expect(URLComponents(url: workspace, resolvingAgainstBaseURL: false)?.queryItems == [
            URLQueryItem(name: "name", value: name)
        ])
    }

    @Test func aRevealMatchesTheFolderReachedThroughALinkBeforeDotDot() async throws {
        let fixture = try NavigationFixture()
        defer { fixture.close() }
        let tree = fixture.tree
        try tree.add(["last/link -> one/two", "last/sibling.txt"])
        let before = tree.snapshot()
        let owner = fixture.delegate.openWindow(at: tree.url("last"), secondPane: tree.url("one"))
        await fixture.settle()
        let left = owner.panes[0], right = owner.panes[1]
        owner.activate(left)
        let throughLink = tree.url("last/link/../file.txt")
        await fixture.delegate.revealInStrata([throughLink, tree.url("last/sibling.txt")]).value
        await fixture.settle()

        #expect(owner.pane === right && fixture.controllers.count == 1)
        #expect(right.browser.selectedURLs.map(\.lastPathComponent) == ["file.txt"])
        #expect(left.browser.selectedURLs.map(\.lastPathComponent) == ["sibling.txt"])
        #expect(left.history.back.isEmpty && right.history.back.isEmpty)
        #expect(tree.snapshot() == before)
    }

    @Test func pathGroupingKeepsPackageNamesRootAndLinksBeforeDotDot() async throws {
        let tree = try TestTree("from/link -> to/inner", "to/inner/", "to/note.txt", "to/Sample.app/")
        let before = tree.snapshot()
        let typed = tree.url("from/link/../note.txt")
        let root = URL(filePath: "/", directoryHint: .isDirectory)
        let places = try await ExternalLocation.read([typed, tree.url("to/Sample.app"), tree.url("to/note.txt"), root], action: .open)
        try #require(places.count == 2)
        #expect(places[0].folder.path == tree.url("to").lexicallyStandardized.path)
        #expect(places[0].selection.map(\.lastPathComponent) == ["note.txt", "Sample.app"])
        #expect(places[1].folder == root && places[1].selection.isEmpty)
        let reveal = try await ExternalLocation.read([root], action: .reveal)
        #expect(reveal == [ExternalLocation(folder: root)])
        #expect(tree.snapshot() == before)
    }
}
