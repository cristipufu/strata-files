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
        #expect(environment.preferences.hiddenSidebarItems == ["folder:/Volumes/Backup"])
    }

    @Test func aHiddenDiskIsShownAgainFromAnyMenuOfTheSidebar() async throws {
        let (sidebar, environment) = try await sidebar([Self.orbstack, Self.backup])
        defer { withExtendedLifetime(environment) {} }
        environment.preferences.hiddenSidebarItems = ["folder:/Volumes/Backup"]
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
        #expect(environment.preferences.hiddenSidebarItems.isEmpty)
        sidebar.updateMenu(menu, for: nil)
        #expect(menu.items.isEmpty)
    }

    @Test func aHiddenDiskThatIsNotMountedIsRememberedButNotOffered() async throws {
        let (sidebar, environment) = try await sidebar([Self.orbstack])
        defer { withExtendedLifetime(environment) {} }
        environment.preferences.hiddenSidebarItems = ["folder:/Volumes/Backup"]
        let menu = NSMenu()
        sidebar.updateMenu(menu, for: nil)
        #expect(menu.items.isEmpty)
        #expect(environment.preferences.hiddenSidebarItems == ["folder:/Volumes/Backup"])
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

    @Test func restoringASectionPreservesItsHiddenRowsAndItsCloudRead() async throws {
        let (sidebar, environment) = try await sidebar([])
        defer { withExtendedLifetime(environment) {} }
        let menu = NSMenu()
        let favorites = try #require(sidebar.sections.first { $0.id == "favorites" })
        let recents = try #require(favorites.items.first)
        let read = try #require(sidebar.cloudRead)
        environment.preferences.hiddenSidebarSections = ["favorites"]
        environment.preferences.hiddenSidebarItems = ["recents"]
        sidebar.menuNeedsUpdate(menu)
        let sections = try #require(hiddenMenu(menu))
        let showFavorites = String(localized: "Show “\(favorites.title)”")
        #expect(titles(sections) == [showFavorites])
        try choose(showFavorites, in: sections)
        #expect(environment.preferences.hiddenSidebarItems == ["recents"])
        sidebar.menuNeedsUpdate(menu)
        let rows = try #require(hiddenMenu(menu))
        try choose(String(localized: "Show “\(recents.title)”"), in: rows)
        #expect(sidebar.sections.first { $0.id == "favorites" }?.items.map(\.target) == [.recents])
        #expect(sidebar.cloudRead == read)
    }

    @Test func restoringDisksWithTheSameNameIdentifiesThePathAndShowsEachOnlyOnce() async throws {
        let second = Place(title: Self.backup.title, url: Self.backup2.url, symbol: "network")
        let (sidebar, environment) = try await sidebar([Self.backup, second, Self.backup])
        defer { withExtendedLifetime(environment) {} }
        environment.preferences.hiddenSidebarItems = Set([Self.backup, second].map { SidebarItem.hideKey(forFolder: $0.url) })
        let menu = NSMenu()
        sidebar.updateMenu(menu, for: nil)
        let hidden = try #require(hiddenMenu(menu))
        let showSecond = String(localized: "Show “\(second.url.path)”")
        #expect(titles(hidden) == [String(localized: "Show “\(Self.backup.url.path)”"), showSecond])
        try choose(showSecond, in: hidden)
        #expect(environment.preferences.hiddenSidebarItems == [SidebarItem.hideKey(forFolder: Self.backup.url)])
    }

    @Test func everySectionCanBeHiddenAndTheEmptySidebarStillOffersThemBack() async throws {
        let (sidebar, environment) = try await sidebar([Self.backup])
        defer { withExtendedLifetime(environment) {} }
        let all = Set(sidebar.sections.map(\.id))
        environment.preferences.hiddenSidebarSections = all
        #expect(sidebar.sections.isEmpty)
        let menu = try #require(sidebar.outline.menu)
        sidebar.menuNeedsUpdate(menu)
        let hidden = try #require(hiddenMenu(menu))
        try #require(!hidden.items.isEmpty && hidden.items.count == all.count)
        hidden.performActionForItem(at: 0)
        #expect(sidebar.sections.count == 1)
    }

    @Test func eachWindowFollowsItsOwnHiddenItemsAndTheyAreKept() async throws {
        let center = NotificationCenter()
        let (first, one) = try await sidebar([Self.backup], preferences: Prefs.isolated(notifications: center))
        let (second, two) = try await sidebar([Self.backup], preferences: Prefs.isolated(notifications: center))
        defer { withExtendedLifetime((one, two)) {} }
        one.preferences.hiddenSidebarItems = ["folder:/Volumes/Backup"]
        one.preferences.hiddenSidebarSections = ["tags"]
        #expect(!locations(first).contains("Backup") && locations(second).contains("Backup"))
        #expect(!first.sections.contains { $0.id == "tags" } && second.sections.contains { $0.id == "tags" })
        let reopened = Prefs(defaults: try #require(UserDefaults(suiteName: one.preferences.domainName)), domainName: one.preferences.domainName)
        #expect(reopened.hiddenSidebarItems == ["folder:/Volumes/Backup"] && reopened.hiddenSidebarSections == ["tags"])
        #expect(two.preferences.hiddenSidebarItems.isEmpty)
    }

    @Test func onlyTheRowsYouCannotRemoveOfferToBeHidden() async throws {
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
            #expect(offered == (row.hideKey != nil), "\(row.title)")
        }
        let allTags = try #require(rows.first { $0.target == .tags })
        sidebar.updateMenu(menu, for: allTags)
        try choose(String(localized: "Hide “\(allTags.title)”"), in: menu)
        #expect(!sidebar.sections.flatMap(\.items).contains { $0.target == .tags })
        sidebar.updateMenu(menu, for: nil)
        try choose(String(localized: "Show “\(allTags.title)”"), in: try #require(hiddenMenu(menu)))
        #expect(sidebar.sections.flatMap(\.items).contains { $0.target == .tags })
    }

    @Test func recentsIsHiddenFromItsMenuAndShownAgainFromHiddenInSidebar() async throws {
        let tree = try TestTree("a/", "b/")
        let (sidebar, environment) = try await sidebar([])
        defer { withExtendedLifetime(environment) {} }
        environment.preferences.favoritePaths = ["a", "b"].map { tree.url($0).path }
        let recents = String(localized: "Recents", comment: "Sidebar item: recently used files")
        func favorites() -> [String] { sidebar.sections.first { $0.id == "favorites" }?.items.map(\.title) ?? [] }
        sidebar.reload()
        #expect(!environment.preferences.hiddenSidebarItems.contains("recents") && favorites() == [recents, "a", "b"])

        let menu = NSMenu()
        sidebar.updateMenu(menu, for: try item(recents, in: sidebar))
        try choose(String(localized: "Hide “\(recents)”"), in: menu)
        #expect(environment.preferences.hiddenSidebarItems.contains("recents") && favorites() == ["a", "b"])
        sidebar.updateMenu(menu, for: try item("a", in: sidebar))
        #expect(!titles(menu).contains(String(localized: "Hide “\(recents)”")))
        sidebar.updateMenu(menu, for: nil)
        try choose(String(localized: "Show “\(recents)”"), in: try #require(hiddenMenu(menu)))
        #expect(!environment.preferences.hiddenSidebarItems.contains("recents") && favorites() == [recents, "a", "b"])
        sidebar.updateMenu(menu, for: nil)
        #expect(menu.items.isEmpty)
        #expect(tree.snapshot() == ["a/", "b/"])
    }

    @Test func aFolderDroppedBetweenFavoritesLandsThereWithOrWithoutRecents() async throws {
        let tree = try TestTree("a/", "b/", "often/")
        for shown in [true, false] {
            let (sidebar, environment) = try await sidebar([])
            defer { withExtendedLifetime(environment) {} }
            environment.preferences.favoritePaths = ["a", "b"].map { tree.url($0).path }
            environment.preferences.hiddenSidebarItems = shown ? [] : ["recents"]
            let favorites = try #require(sidebar.sections.first { $0.id == "favorites" })
            let drag = FileDrag([], offering: .move)
            let writer = NSPasteboardItem()
            writer.setString(tree.url("often").path, forType: .sidebarFavorite)
            drag.draggingPasteboard.clearContents()
            #expect(drag.draggingPasteboard.writeObjects([writer]))
            let beforeB = shown ? 2 : 1
            #expect(sidebar.outlineView(sidebar.outline, validateDrop: drag, proposedItem: favorites,
                                        proposedChildIndex: favorites.items.count + 1) == [])
            #expect(sidebar.outlineView(sidebar.outline, validateDrop: drag, proposedItem: favorites, proposedChildIndex: beforeB) == .move)
            #expect(sidebar.outlineView(sidebar.outline, acceptDrop: drag, item: favorites, childIndex: beforeB))
            for _ in 0..<500 where environment.preferences.favoritePaths?.count != 3 { try await Task.sleep(for: .milliseconds(10)) }
            #expect(environment.preferences.favoritePaths?.map { URL(filePath: $0).lastPathComponent } == ["a", "often", "b"], "shown: \(shown)")
        }
        #expect(tree.snapshot() == ["a/", "b/", "often/"])
    }

    @Test func recentsFollowsEachWindowsOwnSettingAndIsKept() async throws {
        let center = NotificationCenter()
        let (first, one) = try await sidebar([], preferences: Prefs.isolated(notifications: center))
        let (second, two) = try await sidebar([], preferences: Prefs.isolated(notifications: center))
        defer { withExtendedLifetime((one, two)) {} }
        one.preferences.hiddenSidebarItems = ["recents"]
        func hasRecents(_ sidebar: SidebarViewController) -> Bool { sidebar.sections.flatMap(\.items).contains { $0.target == .recents } }
        #expect(!hasRecents(first) && hasRecents(second))
        let reopened = Prefs(defaults: try #require(UserDefaults(suiteName: one.preferences.domainName)), domainName: one.preferences.domainName)
        #expect(reopened.hiddenSidebarItems == ["recents"] && two.preferences.hiddenSidebarItems.isEmpty)
    }

    @Test func theTrashContainersCloudFoldersAndInsightsCanBeHiddenAndShownAgain() async throws {
        let tree = try TestTree("cloud/")
        let cloud = CloudFolder(url: tree.url("cloud").lexicallyStandardized, title: "Cloud")
        let engine = ContainerEngine(socket: "/run/engine.sock", name: "OrbStack", apiVersion: "1.41")
        let environment = try IndependentEnvironment(readPlaces: { _ in PlaceChecks.Snapshot(volumes: [Self.backup]) },
                                                     containerStore: ContainerStore(engine: engine), cloudFolders: { [cloud] })
        defer { withExtendedLifetime(environment) {} }
        environment.preferences.favoritePaths = []
        environment.services.places.refresh()
        await environment.services.places.task?.value
        let sidebar = SidebarViewController(services: environment.services)
        _ = sidebar.view
        await sidebar.cloudRead?.value
        let keys = [SidebarItem.hideKey(forFolder: Trash.home), SidebarItem.containersKey, SidebarItem.hideKey(forFolder: cloud.url),
                    SidebarItem.largeFilesKey, SidebarItem.duplicatesKey]
        func row(_ key: String) -> SidebarItem? { sidebar.sections.flatMap(\.items).first { $0.hideKey == key } }
        let menu = NSMenu()
        for key in keys {
            let shown = try #require(row(key), "\(key)")
            sidebar.updateMenu(menu, for: shown)
            try choose(String(localized: "Hide “\(shown.title)”"), in: menu)
            #expect(row(key) == nil && environment.preferences.hiddenSidebarItems.contains(key), "\(key)")
            sidebar.updateMenu(menu, for: nil)
            try choose(String(localized: "Show “\(shown.title)”"), in: try #require(hiddenMenu(menu)))
            #expect(row(key)?.title == shown.title && environment.preferences.hiddenSidebarItems.isEmpty, "\(key)")
        }
        // The disk beside them is untouched all along, and so is the folder that only looks like the cloud one.
        #expect(locations(sidebar).contains("Backup"))
        #expect(tree.snapshot() == ["cloud/"])
    }

    @Test func aHiddenRowThatIsNotThereNowIsRememberedAndNotOffered() async throws {
        let engine = ContainerEngine(socket: "/run/engine.sock", name: "OrbStack", apiVersion: "1.41")
        let environment = try IndependentEnvironment(readPlaces: { _ in PlaceChecks.Snapshot(volumes: []) }, containerStore: ContainerStore(engine: engine))
        defer { withExtendedLifetime(environment) {} }
        environment.preferences.hiddenSidebarItems = [SidebarItem.containersKey, "folder:/Volumes/Gone"]
        let sidebar = SidebarViewController(services: environment.services)
        _ = sidebar.view
        let menu = NSMenu()
        sidebar.updateMenu(menu, for: nil)
        #expect(sidebar.layout.hiddenRows.map(\.hideKey) == [SidebarItem.containersKey])
        #expect(environment.preferences.hiddenSidebarItems.count == 2)
    }

    @Test func aFavoriteIsRemovedNotHidden() async throws {
        let tree = try TestTree("favorite/")
        let (sidebar, environment) = try await sidebar([])
        defer { withExtendedLifetime(environment) {} }
        environment.preferences.favoritePaths = [tree.url("favorite").path]
        sidebar.reload()
        let row = try item("favorite", in: sidebar)
        #expect(row.hideKey == nil)
        let menu = NSMenu()
        sidebar.updateMenu(menu, for: row)
        #expect(!menu.items.contains { $0.title.hasPrefix("Hide") })
    }
}
