import AppKit
import Testing
@testable import Strata
@testable import StrataFiles
@testable import StrataModel

/// Disks can have a Devices section of their own, apart from Locations. Off unless turned on.
@MainActor struct SidebarDevicesSectionTests {
    private static let main = Place(title: "Macintosh HD", url: URL(filePath: "/Volumes/Macintosh HD", directoryHint: .isDirectory), symbol: "internaldrive")
    private static let backup = Place(title: "Backup", url: URL(filePath: "/Volumes/Backup", directoryHint: .isDirectory), symbol: "externaldrive", isEjectable: true)

    private func sidebar(preferences: Prefs? = nil, ejectFailed: @escaping VolumeEjector.Report = { _, _ in }) async throws
        -> (SidebarViewController, IndependentEnvironment) {
        let environment = try IndependentEnvironment(preferences: preferences,
                                                     readPlaces: { _ in PlaceChecks.Snapshot(volumes: [Self.main, Self.backup]) },
                                                     ejectFailed: ejectFailed)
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

    @Test func aDeviceRowUsesItsOwnEjectorAndRefusesAFavoritesDrag() async throws {
        var failures: [String] = []
        let (sidebar, environment) = try await sidebar(ejectFailed: { failure, _ in failures.append(failure.name) })
        defer { withExtendedLifetime(environment) {} }
        environment.preferences.sidebarSeparatesDevices = true
        sidebar.highlight(.folder(Self.backup.url))
        let selected = try #require(sidebar.outline.item(atRow: sidebar.outline.selectedRow) as? SidebarItem)
        #expect(selected.title == "Backup" && selected.isEjectable)
        let menu = NSMenu()
        sidebar.updateMenu(menu, for: selected)
        let eject = try #require(menu.item(withTitle: String(localized: "Eject “\(selected.title)”")))
        #expect(sidebar.validateMenuItem(eject))
        #expect(sidebar.outlineView(sidebar.outline, pasteboardWriterForItem: selected) == nil)
        #expect(!sidebar.canAddToFavorites(selected))
        menu.performActionForItem(at: menu.index(of: eject))
        let ejector = environment.services.volumeEjector
        let attempt = try #require(ejector.tasks[VolumeEjector.key(Self.backup.url)])
        #expect(!sidebar.validateMenuItem(eject))
        await attempt.value
        #expect(failures == ["Backup"] && ejector.tasks.isEmpty)
        #expect(sidebar.validateMenuItem(eject))
    }

    @Test func movingLocationsBeforeFirstEnablingDevicesKeepsTheTwoTogether() async throws {
        let (sidebar, environment) = try await sidebar()
        defer { withExtendedLifetime(environment) {} }
        let moved = try #require(sidebar.layout.moving("locations", toGap: 0))
        environment.preferences.sidebarSectionOrder = moved
        environment.preferences.sidebarSeparatesDevices = true
        #expect(Array(sidebar.sections.map(\.id).prefix(2)) == ["devices", "locations"])
    }

    @Test func disablingTheDevicesSectionKeepsItsOrderAndOnlyOffersRestoresThatWork() async throws {
        let (sidebar, environment) = try await sidebar()
        defer { withExtendedLifetime(environment) {} }
        let prefs = environment.preferences
        prefs.sidebarSeparatesDevices = true
        prefs.sidebarSectionOrder = ["devices", "favorites", "tags", "locations"]
        prefs.hiddenSidebarSections = ["devices"]
        prefs.hiddenSidebarItems = [SidebarItem.hideKey(forFolder: Self.backup.url)]
        prefs.sidebarSeparatesDevices = false
        #expect(!sidebar.layout.hiddenSections.contains { $0.id == "devices" })
        #expect(sidebar.layout.hiddenRows.map(\.title) == ["Backup"])
        #expect(titles(of: "locations", in: sidebar)?.contains("Macintosh HD") == true)
        prefs.sidebarSectionOrder = try #require(sidebar.layout.moving("tags", toGap: 0))
        prefs.sidebarSeparatesDevices = true
        #expect(sidebar.layout.hiddenSections.map(\.id) == ["devices"])
        #expect(sidebar.layout.hiddenRows.isEmpty)
        prefs.hiddenSidebarSections = []
        #expect(Array(sidebar.sections.map(\.id).prefix(2)) == ["devices", "tags"])
        #expect(titles(of: "devices", in: sidebar) == ["Macintosh HD"])
        prefs.hiddenSidebarItems = []
        #expect(titles(of: "devices", in: sidebar) == ["Macintosh HD", "Backup"])
    }

    @Test func aSelectedDiskFollowsItsSectionEvenWhenTheSameFolderIsAFavorite() async throws {
        let (sidebar, environment) = try await sidebar()
        defer { withExtendedLifetime(environment) {} }
        environment.preferences.favoritePaths = [Self.backup.url.path]
        var navigations = 0
        sidebar.onSelect = { [weak sidebar] target in
            navigations += 1
            sidebar?.highlight(target)
        }
        func select(_ id: String) throws {
            let group = try #require(sidebar.sections.first { $0.id == id })
            let item = try #require(group.items.first { $0.url == Self.backup.url })
            let row = sidebar.outline.row(forItem: item)
            try #require(row >= 0)
            sidebar.outline.selectRowIndexes([row], byExtendingSelection: false)
        }
        func selectedSection() -> String? {
            guard let item = sidebar.outline.item(atRow: sidebar.outline.selectedRow) else { return nil }
            return (sidebar.outline.parent(forItem: item) as? SidebarSection)?.id
        }
        try select("locations")
        try #require(selectedSection() == "locations" && navigations == 1)
        let read = sidebar.cloudRead
        environment.preferences.sidebarSeparatesDevices = true
        #expect(selectedSection() == "devices")
        environment.preferences.sidebarSeparatesDevices = false
        #expect(selectedSection() == "locations")
        #expect(navigations == 1)
        try select("favorites")
        environment.preferences.sidebarSeparatesDevices = true
        #expect(selectedSection() == "favorites" && navigations == 2)
        #expect(sidebar.cloudRead == read)
    }

    @Test func theSettingLivesOnTheAppearancePageAndIsFoundBySearch() {
        let entry = SettingsCatalog.entry(for: .separateDevices)
        #expect(entry?.page == .appearance)
        #expect(entry?.title == String(localized: "Devices in their own section"))
        #expect(SettingsCatalog.entries.filter { $0.id == .separateDevices }.count == 1)
    }
}
