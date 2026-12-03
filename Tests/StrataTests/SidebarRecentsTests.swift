import AppKit
import Testing
@testable import Strata
@testable import StrataModel

/// Recents leads the Favorites until it's hidden from its own menu or from Settings, and Favorites can bring it back.
@MainActor struct SidebarRecentsTests {
    private func sidebar(_ tree: TestTree, preferences: Prefs? = nil) throws -> (SidebarViewController, IndependentEnvironment) {
        let environment = try IndependentEnvironment(preferences: preferences)
        environment.preferences.favoritePaths = ["a", "b"].map { tree.url($0).path }
        let sidebar = SidebarViewController(services: environment.services)
        _ = sidebar.view
        return (sidebar, environment)
    }

    private func favorites(_ sidebar: SidebarViewController) -> [String] {
        sidebar.sections.first { $0.id == "favorites" }?.items.map(\.title) ?? []
    }

    private func titles(of menu: NSMenu) -> [String] { menu.items.map(\.title) }

    @Test func recentsLeadsFavoritesUntilItsMenuHidesItAndFavoritesBringItBack() throws {
        let tree = try TestTree("a/", "b/")
        let (sidebar, environment) = try sidebar(tree)
        defer { withExtendedLifetime(environment) {} }
        let recents = String(localized: "Recents", comment: "Sidebar item: recently used files")
        #expect(environment.preferences.sidebarShowsRecents)
        #expect(favorites(sidebar) == [recents, "a", "b"])

        let row = try #require(sidebar.sections.first { $0.id == "favorites" }?.items.first)
        let menu = NSMenu()
        sidebar.updateMenu(menu, for: row)
        let hide = try #require(menu.items.first { $0.title == String(localized: "Hide Recents", comment: "Sidebar menu: take Recents out of Favorites") })
        #expect(!menu.items.contains { $0.title == String(localized: "Show Recents", comment: "Sidebar menu: put Recents back in Favorites") })
        menu.performActionForItem(at: menu.index(of: hide))
        #expect(!environment.preferences.sidebarShowsRecents)
        #expect(favorites(sidebar) == ["a", "b"])

        let header = try #require(sidebar.sections.first { $0.id == "favorites" })
        sidebar.updateMenu(menu, for: header)
        let show = try #require(menu.items.first { $0.title == String(localized: "Show Recents", comment: "Sidebar menu: put Recents back in Favorites") })
        menu.performActionForItem(at: menu.index(of: show))
        #expect(environment.preferences.sidebarShowsRecents)
        #expect(favorites(sidebar) == [recents, "a", "b"])
        #expect(tree.snapshot() == ["a/", "b/"])
    }

    @Test func otherRowsNeverOfferToHideRecentsAndOtherSectionsNeverOfferToShowIt() throws {
        let tree = try TestTree("a/", "b/")
        let (sidebar, environment) = try sidebar(tree)
        defer { withExtendedLifetime(environment) {} }
        environment.preferences.sidebarShowsRecents = false
        let hide = String(localized: "Hide Recents", comment: "Sidebar menu: take Recents out of Favorites")
        let show = String(localized: "Show Recents", comment: "Sidebar menu: put Recents back in Favorites")
        let menu = NSMenu()
        for section in sidebar.sections {
            sidebar.updateMenu(menu, for: section)
            #expect(titles(of: menu).contains(show) == (section.id == "favorites"), "\(section.id)")
            for item in section.items {
                sidebar.updateMenu(menu, for: item)
                #expect(!titles(of: menu).contains(hide), "\(item.title)")
            }
        }
    }

    @Test func eachWindowFollowsItsOwnSettingAndItIsKept() throws {
        let tree = try TestTree("a/", "b/")
        let center = NotificationCenter()
        let (first, one) = try sidebar(tree, preferences: Prefs.isolated(notifications: center))
        let (second, two) = try sidebar(tree, preferences: Prefs.isolated(notifications: center))
        defer { withExtendedLifetime((one, two)) {} }
        one.preferences.sidebarShowsRecents = false
        #expect(favorites(first) == ["a", "b"] && favorites(second).count == 3)
        let reopened = Prefs(defaults: try #require(UserDefaults(suiteName: one.preferences.domainName)), domainName: one.preferences.domainName)
        #expect(!reopened.sidebarShowsRecents && two.preferences.sidebarShowsRecents)
    }

    @Test func aFolderDroppedBetweenFavoritesLandsThereWithOrWithoutRecents() async throws {
        let tree = try TestTree("a/", "b/", "often/")
        for shown in [true, false] {
            let (sidebar, environment) = try sidebar(tree)
            defer { withExtendedLifetime(environment) {} }
            environment.preferences.sidebarShowsRecents = shown
            let favorites = try #require(sidebar.sections.first { $0.id == "favorites" })
            let drag = FileDrag([], offering: .move)
            let writer = NSPasteboardItem()
            writer.setString(tree.url("often").path, forType: .sidebarFavorite)
            drag.draggingPasteboard.clearContents()
            #expect(drag.draggingPasteboard.writeObjects([writer]))
            let beforeB = shown ? 2 : 1
            #expect(sidebar.outlineView(sidebar.outline, validateDrop: drag, proposedItem: favorites, proposedChildIndex: beforeB) == .move)
            #expect(sidebar.outlineView(sidebar.outline, acceptDrop: drag, item: favorites, childIndex: beforeB))
            for _ in 0..<500 where environment.preferences.favoritePaths?.count != 3 { try await Task.sleep(for: .milliseconds(10)) }
            #expect(environment.preferences.favoritePaths?.map { URL(filePath: $0).lastPathComponent } == ["a", "often", "b"], "shown: \(shown)")
        }
        #expect(tree.snapshot() == ["a/", "b/", "often/"])
    }

    @Test func aFavoriteCanBeReorderedWithOrWithoutRecents() throws {
        let tree = try TestTree("a/", "b/")
        let (sidebar, environment) = try sidebar(tree)
        defer { withExtendedLifetime(environment) {} }
        for shown in [true, false] {
            environment.preferences.sidebarShowsRecents = shown
            let favorites = try #require(sidebar.sections.first { $0.id == "favorites" })
            let first = try #require(favorites.items.first { $0.title == "a" })
            let writer = try #require(sidebar.outlineView(sidebar.outline, pasteboardWriterForItem: first) as? NSPasteboardItem)
            let drag = FileDrag([], offering: .move)
            drag.draggingPasteboard.clearContents()
            #expect(drag.draggingPasteboard.writeObjects([writer]))
            #expect(sidebar.outlineView(sidebar.outline, validateDrop: drag, proposedItem: favorites, proposedChildIndex: 0) == .move)
        }
    }
}
