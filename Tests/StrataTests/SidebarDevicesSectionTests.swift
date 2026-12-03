import AppKit
import Testing
@testable import Strata
@testable import StrataFiles
@testable import StrataModel

/// Disks can have a Devices section of their own, apart from Locations. Off unless turned on.
@MainActor struct SidebarDevicesSectionTests {
    private static let main = Place(title: "Macintosh HD", url: URL(filePath: "/Volumes/Macintosh HD", directoryHint: .isDirectory), symbol: "internaldrive")
    private static let backup = Place(title: "Backup", url: URL(filePath: "/Volumes/Backup", directoryHint: .isDirectory), symbol: "externaldrive", isEjectable: true)

    private func sidebar(preferences: Prefs? = nil) async throws -> (SidebarViewController, IndependentEnvironment) {
        let environment = try IndependentEnvironment(preferences: preferences,
                                                     readPlaces: { _ in PlaceChecks.Snapshot(volumes: [Self.main, Self.backup]) })
        environment.preferences.favoritePaths = []
        environment.services.places.refresh()
        await environment.services.places.task?.value
        let sidebar = SidebarViewController(services: environment.services)
        _ = sidebar.view
        return (sidebar, environment)
    }

    private func titles(of id: String, in sidebar: SidebarViewController) -> [String]? {
        sidebar.sections.first { $0.id == id }?.items.map(\.title)
    }

    @Test func disksStayInLocationsUnlessTheyHaveASectionOfTheirOwn() async throws {
        let (sidebar, environment) = try await sidebar()
        defer { withExtendedLifetime(environment) {} }
        #expect(!environment.preferences.sidebarSeparatesDevices)
        #expect(titles(of: "devices", in: sidebar) == nil)
        #expect(titles(of: "locations", in: sidebar)?.prefix(2) == ["Macintosh HD", "Backup"])
    }

    @Test func turningItOnMovesTheDisksAboveLocationsAtOnceAndOffPutsThemBack() async throws {
        let (sidebar, environment) = try await sidebar()
        defer { withExtendedLifetime(environment) {} }
        let before = sidebar.sections.map(\.id)
        environment.preferences.sidebarSeparatesDevices = true
        #expect(titles(of: "devices", in: sidebar) == ["Macintosh HD", "Backup"])
        #expect(titles(of: "locations", in: sidebar)?.contains("Macintosh HD") == false)
        #expect(titles(of: "locations", in: sidebar)?.contains(String(localized: "Trash", comment: "Sidebar item: the Trash")) == true)
        let ids = sidebar.sections.map(\.id)
        #expect(ids.firstIndex(of: "devices") == ids.firstIndex(of: "locations").map { $0 - 1 })
        #expect(ids.filter { $0 != "devices" } == before)

        environment.preferences.sidebarSeparatesDevices = false
        #expect(sidebar.sections.map(\.id) == before)
        #expect(titles(of: "locations", in: sidebar)?.prefix(2) == ["Macintosh HD", "Backup"])
    }

    @Test func aWindowFollowsOnlyItsOwnSettingAndTheSettingIsKept() async throws {
        let center = NotificationCenter()
        let (first, one) = try await sidebar(preferences: Prefs.isolated(notifications: center))
        let (second, two) = try await sidebar(preferences: Prefs.isolated(notifications: center))
        defer { withExtendedLifetime((one, two)) {} }
        one.preferences.sidebarSeparatesDevices = true
        #expect(titles(of: "devices", in: first) != nil && titles(of: "devices", in: second) == nil)
        let reopened = Prefs(defaults: try #require(UserDefaults(suiteName: one.preferences.domainName)), domainName: one.preferences.domainName)
        #expect(reopened.sidebarSeparatesDevices)
        #expect(!two.preferences.sidebarSeparatesDevices)
    }

    @Test func aSavedSectionOrderGetsTheDevicesRightAboveWhereLocationsWas() async throws {
        let (sidebar, environment) = try await sidebar()
        defer { withExtendedLifetime(environment) {} }
        environment.preferences.sidebarSectionOrder = ["tags", "locations"]
        environment.preferences.sidebarSeparatesDevices = true
        #expect(Array(sidebar.sections.map(\.id).prefix(3)) == ["tags", "devices", "locations"])
    }

    @Test func aDeviceRowIsSelectedEjectedAndDraggedLikeADiskInLocations() async throws {
        let (sidebar, environment) = try await sidebar()
        defer { withExtendedLifetime(environment) {} }
        environment.preferences.sidebarSeparatesDevices = true
        sidebar.highlight(.folder(Self.backup.url))
        let selected = try #require(sidebar.outline.item(atRow: sidebar.outline.selectedRow) as? SidebarItem)
        #expect(selected.title == "Backup" && selected.isEjectable)
        let menu = NSMenu()
        sidebar.updateMenu(menu, for: selected)
        #expect(menu.items.contains { $0.title.contains("Eject") })
        #expect(!sidebar.canAddToFavorites(selected))
    }

    @Test func theSettingLivesOnTheAppearancePageAndIsFoundBySearch() {
        let entry = SettingsCatalog.entry(for: .separateDevices)
        #expect(entry?.page == .appearance)
        #expect(entry?.title == String(localized: "Devices in their own section"))
        #expect(SettingsCatalog.entries.filter { $0.id == .separateDevices }.count == 1)
    }
}
