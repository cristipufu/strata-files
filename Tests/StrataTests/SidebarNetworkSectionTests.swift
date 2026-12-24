import AppKit
import Testing
@testable import Strata
@testable import StrataFiles
@testable import StrataModel

/// Servers found on the local network have a section of their own, as in Finder.
@MainActor struct SidebarNetworkSectionTests {
    private static let studio = NearbyServer(name: "Studio", type: .smb, domain: "local.")
    private static let studioLogin = NearbyServer(name: "Studio", type: .sftp, domain: "local.")
    private static let attic = NearbyServer(name: "Attic", type: .ftp, domain: "local.")

    private final class Fixture {
        let network = ControlledNearbyServers()
        let environment: IndependentEnvironment
        let sidebar: SidebarViewController
        var preferences: Prefs { environment.preferences }

        init() throws {
            environment = try IndependentEnvironment(readPlaces: { _ in .init() }, nearbyServers: { [network] in network })
            sidebar = SidebarViewController(services: environment.services)
            _ = sidebar.view
        }

        var rows: [SidebarItem] { sidebar.sections.first { $0.id == "network" }?.items ?? [] }
        var titles: [String] { rows.map(\.title) }
    }

    @Test func serversAreListedWhileTheyAreFoundAndTheSectionGoesWithTheLast() throws {
        let fixture = try Fixture()
        #expect(fixture.network.starts == 0)
        fixture.sidebar.viewDidAppear()
        #expect(fixture.network.starts == 1 && fixture.rows.isEmpty)
        fixture.network.find([Self.attic, Self.studio])
        #expect(fixture.titles == ["Attic", "Studio"])
        #expect(fixture.rows.map(\.target) == [.nearby(Self.attic), .nearby(Self.studio)])
        #expect(fixture.rows.map(\.symbol) == ["server.rack", "network"])
        fixture.network.find([Self.studio])
        #expect(fixture.titles == ["Studio"])
        fixture.network.find([])
        #expect(!fixture.sidebar.sections.contains { $0.id == "network" })
        fixture.sidebar.viewDidAppear()
        #expect(fixture.network.starts == 1)
    }

    @Test func aComputerFoundTwiceSaysHowEachRowConnects() throws {
        let fixture = try Fixture()
        fixture.sidebar.viewDidAppear()
        fixture.network.find([Self.attic, Self.studio, Self.studioLogin])
        #expect(fixture.titles == ["Attic", "Studio · SMB", "Studio · SFTP"])
        #expect(fixture.rows.map(\.help) == ["FTP", "SMB", "SFTP"])
    }

    @Test func nothingIsLookedForWhileTheSectionCannotBeSeen() throws {
        let fixture = try Fixture()
        let sidebar = fixture.sidebar, network = fixture.network
        let changes: [(hide: () -> Void, show: () -> Void)] = [
            ({ sidebar.viewDidDisappear() }, { sidebar.viewDidAppear() }),
            ({ fixture.preferences.sidebarShowsTree = true }, { fixture.preferences.sidebarShowsTree = false }),
            ({ fixture.preferences.hiddenSidebarSections = ["network"] }, { fixture.preferences.hiddenSidebarSections = [] }),
        ]
        sidebar.viewDidAppear()
        for change in changes {
            network.find([Self.studio])
            #expect(network.isBrowsing && fixture.titles == ["Studio"])
            change.hide()
            #expect(!network.isBrowsing && fixture.rows.isEmpty)
            change.show()
            #expect(network.isBrowsing && fixture.rows.isEmpty)
        }
        network.find([Self.studio])
        sidebar.stopBackgroundWork()
        #expect(!network.isBrowsing)
        sidebar.viewDidAppear()
        #expect(!network.isBrowsing && network.starts == changes.count + 1)
    }

    @Test func oneServerOrTheSectionCanBeHiddenAndShownAgain() throws {
        let fixture = try Fixture()
        fixture.sidebar.viewDidAppear()
        fixture.network.find([Self.attic, Self.studio, Self.studioLogin])
        let key = try #require(fixture.rows.first { $0.target == .nearby(Self.studioLogin) }?.hideKey)
        #expect(Set(fixture.rows.compactMap(\.hideKey)).count == 3)
        fixture.preferences.hiddenSidebarItems = [key]
        #expect(fixture.rows.map(\.target) == [.nearby(Self.attic), .nearby(Self.studio)])
        #expect(fixture.sidebar.layout.hiddenRows.map(\.hideKey) == [key])
        fixture.preferences.hiddenSidebarSections = ["network"]
        #expect(fixture.sidebar.layout.hiddenSections.map(\.id) == ["network"])
    }

    @Test func thisMacIsLeftOut() throws {
        let fixture = try Fixture()
        fixture.network.thisComputer = "Studio"
        fixture.sidebar.viewDidAppear()
        fixture.network.find([Self.attic, Self.studio, Self.studioLogin, NearbyServer(name: "Studio 2", type: .smb, domain: "local.")])
        #expect(fixture.titles == ["Attic", "Studio 2"])
        fixture.network.find([Self.studio])
        #expect(!fixture.sidebar.sections.contains { $0.id == "network" })
    }

    @Test func aSearchThatFailedStartsAgainWhenYouComeBackToTheApp() throws {
        let fixture = try Fixture()
        let comeBack = Notification(name: NSApplication.didBecomeActiveNotification)
        fixture.sidebar.viewDidAppear()
        fixture.network.find([Self.studio])
        fixture.sidebar.applicationBecameActive(comeBack)
        #expect(fixture.network.starts == 1 && fixture.titles == ["Studio"])
        fixture.network.fail(POSIXError(.EPERM))
        #expect(fixture.network.starts == 1)
        fixture.sidebar.applicationBecameActive(comeBack)
        #expect(fixture.network.starts == 2 && fixture.rows.isEmpty)
        fixture.network.find([Self.attic])
        fixture.sidebar.applicationBecameActive(comeBack)
        #expect(fixture.network.starts == 2 && fixture.titles == ["Attic"])
        fixture.network.fail(POSIXError(.EPERM))
        fixture.sidebar.viewDidDisappear()
        fixture.sidebar.applicationBecameActive(comeBack)
        #expect(fixture.network.starts == 2 && !fixture.network.isBrowsing)
    }

    @Test func aSavedSectionOrderGetsTheNetworkRightBelowServers() {
        let ids = ["favorites", "locations", "servers", "network", "tags"]
        let sections = ids.map { SidebarSection(id: $0, title: $0, items: [SidebarItem(title: $0, target: .recents, symbol: "clock")]) }
        func order(_ saved: [String]) -> [String] { SidebarSectionLayout(sections, saved: saved).visible.map(\.id) }
        #expect(order([]) == ids)
        #expect(order(["tags", "servers", "favorites", "locations"]) == ["tags", "servers", "network", "favorites", "locations"])
        #expect(order(["network", "tags", "servers", "favorites", "locations"]) == ["network", "tags", "servers", "favorites", "locations"])
    }
}
