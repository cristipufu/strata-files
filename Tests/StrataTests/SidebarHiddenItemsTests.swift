import AppKit
import Testing
@testable import Strata
@testable import StrataFiles
@testable import StrataModel

/// Disks and whole sections can be hidden from the sidebar, and are shown again from its menus.
@MainActor struct SidebarHiddenItemsTests {
    private static let orbstack = Place(title: "OrbStack", url: URL(filePath: "/Volumes/OrbStack", directoryHint: .isDirectory), symbol: "network", isEjectable: true)
    private static let backup = Place(title: "Backup", url: URL(filePath: "/Volumes/Backup", directoryHint: .isDirectory), symbol: "externaldrive", isEjectable: true)
    private static let backup2 = Place(title: "Backup 2", url: URL(filePath: "/Volumes/Backup 2", directoryHint: .isDirectory), symbol: "externaldrive", isEjectable: true)

    private func sidebar(_ disks: [Place], preferences: Prefs? = nil) async throws -> (SidebarViewController, IndependentEnvironment) {
        let environment = try IndependentEnvironment(preferences: preferences, readPlaces: { _ in PlaceChecks.Snapshot(volumes: disks) })
        environment.preferences.favoritePaths = []
        environment.services.places.refresh()
        await environment.services.places.task?.value
        let sidebar = SidebarViewController(services: environment.services)
        _ = sidebar.view
        return (sidebar, environment)
    }

    private func locations(_ sidebar: SidebarViewController) -> [String] {
        sidebar.sections.first { $0.id == "locations" }?.items.map(\.title) ?? []
    }

    private func item(_ title: String, in sidebar: SidebarViewController) throws -> SidebarItem {
        try #require(sidebar.sections.flatMap(\.items).first { $0.title == title })
    }

    private func titles(_ menu: NSMenu) -> [String] { menu.items.map(\.title) }

    private func hiddenMenu(_ menu: NSMenu) -> NSMenu? {
        menu.items.first { $0.title == String(localized: "Hidden in Sidebar") }?.submenu
    }

    private func choose(_ title: String, in menu: NSMenu) throws {
        let entry = try #require(menu.items.first { $0.title == title })
        menu.performActionForItem(at: menu.index(of: entry))
    }

    private let hideBackup = String(localized: "Hide “\("Backup")”")
    private let showBackup = String(localized: "Show “\("Backup")”")

    @Test func aDiskIsHiddenFromItsMenuAndOnlyThatDisk() async throws {
        let (sidebar, environment) = try await sidebar([Self.orbstack, Self.backup, Self.backup2])
        defer { withExtendedLifetime(environment) {} }
        let menu = NSMenu()
        sidebar.updateMenu(menu, for: try item("Backup", in: sidebar))
        #expect(!titles(menu).contains("Hide “Backup 2”"))
        try choose(hideBackup, in: menu)
        #expect(locations(sidebar).prefix(2) == ["OrbStack", "Backup 2"])
        #expect(locations(sidebar).contains(String(localized: "Trash", comment: "Sidebar item: the Trash")))
        #expect(environment.preferences.hiddenSidebarDisks == ["/Volumes/Backup"])
    }

    @Test func aHiddenDiskIsShownAgainFromAnyMenuOfTheSidebar() async throws {
        let (sidebar, environment) = try await sidebar([Self.orbstack, Self.backup])
        defer { withExtendedLifetime(environment) {} }
        environment.preferences.hiddenSidebarDisks = ["/Volumes/Backup"]
        #expect(!locations(sidebar).contains("Backup"))
        let menu = NSMenu()
        sidebar.updateMenu(menu, for: try item("OrbStack", in: sidebar))
        #expect(hiddenMenu(menu).map(titles) == [showBackup])
        sidebar.updateMenu(menu, for: try #require(sidebar.sections.first { $0.id == "locations" }))
        #expect(hiddenMenu(menu).map(titles) == [showBackup])
        sidebar.updateMenu(menu, for: nil)
        let hidden = try #require(hiddenMenu(menu))
        try choose(showBackup, in: hidden)
        #expect(locations(sidebar).prefix(2) == ["OrbStack", "Backup"])
        #expect(environment.preferences.hiddenSidebarDisks.isEmpty)
        sidebar.updateMenu(menu, for: nil)
        #expect(menu.items.isEmpty)
    }

    @Test func aHiddenDiskThatIsNotMountedIsRememberedButNotOffered() async throws {
        let (sidebar, environment) = try await sidebar([Self.orbstack])
        defer { withExtendedLifetime(environment) {} }
        environment.preferences.hiddenSidebarDisks = ["/Volumes/Backup"]
        let menu = NSMenu()
        sidebar.updateMenu(menu, for: nil)
        #expect(menu.items.isEmpty)
        #expect(environment.preferences.hiddenSidebarDisks == ["/Volumes/Backup"])
    }

    @Test func aSectionIsHiddenFromItsTitleAndShownAgainFromTheEmptySpace() async throws {
        let (sidebar, environment) = try await sidebar([Self.backup])
        defer { withExtendedLifetime(environment) {} }
        let before = sidebar.sections.map(\.id)
        let locations = try #require(sidebar.sections.first { $0.id == "locations" })
        let menu = NSMenu()
        sidebar.updateMenu(menu, for: locations)
        try choose(String(localized: "Hide “\(locations.title)”"), in: menu)
        #expect(sidebar.sections.map(\.id) == before.filter { $0 != "locations" })
        #expect(environment.preferences.hiddenSidebarSections == ["locations"])
        sidebar.updateMenu(menu, for: nil)
        try choose(String(localized: "Show “\(locations.title)”"), in: try #require(hiddenMenu(menu)))
        #expect(sidebar.sections.map(\.id) == before)
        #expect(environment.preferences.hiddenSidebarSections.isEmpty)
    }

    @Test func aHiddenSectionKeepsItsPlaceInTheOrderYouGaveIt() async throws {
        let (sidebar, environment) = try await sidebar([Self.backup])
        defer { withExtendedLifetime(environment) {} }
        environment.preferences.sidebarSectionOrder = ["locations", "favorites"]
        let ordered = sidebar.sections.map(\.id)
        try #require(Array(ordered.prefix(2)) == ["locations", "favorites"])
        environment.preferences.hiddenSidebarSections = ["locations"]
        #expect(sidebar.sections.first?.id == "favorites")
        environment.preferences.hiddenSidebarSections = []
        #expect(sidebar.sections.map(\.id) == ordered)
    }

    @Test func everySectionCanBeHiddenAndTheEmptySidebarStillOffersThemBack() async throws {
        let (sidebar, environment) = try await sidebar([Self.backup])
        defer { withExtendedLifetime(environment) {} }
        let all = Set(sidebar.sections.map(\.id))
        environment.preferences.hiddenSidebarSections = all
        #expect(sidebar.sections.isEmpty)
        let menu = NSMenu()
        sidebar.updateMenu(menu, for: nil)
        let hidden = try #require(hiddenMenu(menu))
        #expect(hidden.items.count == all.count)
        hidden.performActionForItem(at: 0)
        #expect(sidebar.sections.count == 1)
    }

    @Test func eachWindowFollowsItsOwnHiddenItemsAndTheyAreKept() async throws {
        let center = NotificationCenter()
        let (first, one) = try await sidebar([Self.backup], preferences: Prefs.isolated(notifications: center))
        let (second, two) = try await sidebar([Self.backup], preferences: Prefs.isolated(notifications: center))
        defer { withExtendedLifetime((one, two)) {} }
        one.preferences.hiddenSidebarDisks = ["/Volumes/Backup"]
        one.preferences.hiddenSidebarSections = ["tags"]
        #expect(!locations(first).contains("Backup") && locations(second).contains("Backup"))
        #expect(!first.sections.contains { $0.id == "tags" } && second.sections.contains { $0.id == "tags" })
        let reopened = Prefs(defaults: try #require(UserDefaults(suiteName: one.preferences.domainName)), domainName: one.preferences.domainName)
        #expect(reopened.hiddenSidebarDisks == ["/Volumes/Backup"] && reopened.hiddenSidebarSections == ["tags"])
        #expect(two.preferences.hiddenSidebarDisks.isEmpty)
    }

    @Test func onlyDisksOfferToBeHidden() async throws {
        let tree = try TestTree("favorite/")
        let (sidebar, environment) = try await sidebar([Self.backup])
        defer { withExtendedLifetime(environment) {} }
        environment.preferences.favoritePaths = [tree.url("favorite").path]
        let menu = NSMenu()
        let rows = sidebar.sections.flatMap(\.items)
        try #require(rows.contains { $0.title == "favorite" })
        try #require(rows.contains { $0.title == "Backup" } && rows.count > 2)
        for row in rows {
            sidebar.updateMenu(menu, for: row)
            let offered = menu.items.contains { $0.title == String(localized: "Hide “\(row.title)”") }
            #expect(offered == row.isDisk, "\(row.title)")
        }
    }
}
