import AppKit
import Testing
@testable import Strata
@testable import StrataConnections
@testable import StrataFiles
@testable import StrataModel

/// Clicking a server in the sidebar's Network section.
@MainActor struct NearbyServerNavigationTests {
    private static let share = NearbyServer(name: "Studio", type: .smb, domain: "local.")
    private static let login = NearbyServer(name: "Attic", type: .sftp, domain: "local.")

    private final class Fixture {
        let files: TestTree
        let network = ControlledNearbyServers()
        let mounts = ControlledServerMounts()
        let environment: IndependentEnvironment
        let window: BrowserWindowController
        private(set) var sheets: () -> [ConnectToServerController] = { [] }
        private(set) var alerts: () -> [String] = { [] }

        init() throws {
            _ = NSApplication.shared
            files = try TestTree("home/", "other/", "share/")
            var sheets: [ConnectToServerController] = [], alerts: [String] = []
            var windows = BrowserWindows.headless
            windows.presentSheet = { _, sheet in if let sheet = sheet as? ConnectToServerController { sheets.append(sheet) } }
            windows.sheet = { alert, _, _ in alerts.append(alert.messageText) }
            environment = try IndependentEnvironment(windows: windows, readPlaces: { _ in .init() }, nearbyServers: { [network] in network },
                                                     homeFolder: files.url("home"), mounter: mounts.mounter)
            window = BrowserWindowController(location: files.url("home"), services: environment.services)
            self.sheets = { sheets }
            self.alerts = { alerts }
        }

        func select(_ server: NearbyServer) throws {
            let outline = window.split.sidebar.outline
            let row = try #require((0..<outline.numberOfRows).first { (outline.item(atRow: $0) as? SidebarItem)?.target == .nearby(server) })
            try #require(outline.selectedRow != row)
            outline.selectRowIndexes([row], byExtendingSelection: false)
        }

        /// Return on the row, which does what a click does.
        func open(_ server: NearbyServer) throws -> Task<Void, Never> {
            try select(server)
            try #require(window.split.sidebar.outline.onReturn?() == true)
            return try #require(window.pane.opening.task)
        }

        func close() {
            window.window?.close()
            #expect(files.snapshot() == ["home/", "other/", "share/"])
        }
    }

    private func fixture() throws -> Fixture {
        let fixture = try Fixture()
        fixture.window.split.sidebar.viewDidAppear()
        fixture.network.find([Self.login, Self.share])
        return fixture
    }

    @Test func movingThroughTheRowsWithTheArrowKeysConnectsToNothing() throws {
        let fixture = try fixture()
        defer { fixture.close() }
        for server in [Self.login, Self.share] {
            try fixture.select(server)
            #expect(fixture.window.pane.opening.task == nil && fixture.network.resolved.isEmpty)
        }
    }

    @Test func aRowChosenWithTheArrowKeysStaysChosenWhileServersComeAndGo() throws {
        let fixture = try fixture()
        defer { fixture.close() }
        let outline = fixture.window.split.sidebar.outline
        let newcomer = NearbyServer(name: "Basement", type: .smb, domain: "local.")
        func chosen() -> SidebarTarget? { (outline.item(atRow: outline.selectedRow) as? SidebarItem)?.target }
        let before = chosen()
        try fixture.select(Self.share)
        for found in [[Self.login, newcomer, Self.share], [Self.share]] {
            fixture.network.find(found)
            #expect(chosen() == .nearby(Self.share))
        }
        fixture.network.find([Self.login])
        #expect(chosen() == before && fixture.network.resolved.isEmpty)
    }

    @Test func aLoginIsNotAskedForOverAnotherTab() async throws {
        let fixture = try fixture()
        defer { fixture.close() }
        let window = fixture.window, asking = window.pane
        let work = window.openNearby(Self.login)
        await fixture.network.waitForResolutions(1)
        let other = try #require(window.openPaneTab(at: fixture.files.url("other")))
        #expect(window.showTab(other) && !window.isOnShow(asking))
        fixture.network.finish(0, Result { try Self.login.resolved(host: "attic.local.", port: 2222) })
        await work.value
        #expect(!work.isCancelled && fixture.sheets().isEmpty && fixture.alerts().isEmpty)
    }

    @Test func connectToServerLooksWithTheWindowsBrowserAndOnlyItsOwnChoiceIsRemembered() async throws {
        let fixture = try fixture()
        defer { fixture.close() }
        let settings = fixture.environment.services.connectionSettings
        settings.kind = .s3
        let work = try fixture.open(Self.login)
        await fixture.network.waitForResolutions(1)
        fixture.network.finish(0, Result { try Self.login.resolved(host: "attic.local.", port: 2222) })
        await work.value
        #expect(fixture.sheets().count == 1 && settings.kind == .s3)
        let sheet = try #require(fixture.sheets().first)
        sheet.pick(try Self.login.resolved(host: "attic.local.", port: 2222))
        #expect(settings.kind == .sftp)
        let starts = fixture.network.starts
        let picker = sheet.nearbyPicker()
        _ = picker.view
        picker.viewWillAppear()
        #expect(fixture.network.starts == starts + 1)
        picker.viewWillDisappear()
    }

    @Test func aShareIsMountedAndBrowsedWithoutBeingSaved() async throws {
        let fixture = try fixture()
        defer { fixture.close() }
        let work = try fixture.open(Self.share)
        await fixture.network.waitForResolutions(1)
        fixture.network.finish(0, Result { try Self.share.resolved(host: "studio.local.", port: 445) })
        await fixture.mounts.waitForStarts(1)
        await fixture.mounts.finish(0, .success(fixture.files.url("share")))
        await work.value
        #expect(await fixture.mounts.addresses.map(\.absoluteString) == ["smb://studio.local:445"])
        #expect(fixture.network.resolved == [Self.share])
        #expect(fixture.window.location == fixture.files.url("share").standardizedFileURL)
        let services = fixture.environment.services
        #expect(services.remote.shares.all.isEmpty && services.connectionSettings.recents.isEmpty)
        #expect(fixture.sheets().isEmpty && fixture.alerts().isEmpty)
    }

    @Test func aServerThatNeedsALoginOpensConnectToServerFilledIn() async throws {
        let fixture = try fixture()
        defer { fixture.close() }
        for count in 1...2 {
            let work = try fixture.open(Self.login)
            await fixture.network.waitForResolutions(count)
            fixture.network.finish(count - 1, Result { try Self.login.resolved(host: "attic.local.", port: 2222) })
            await work.value
            #expect(fixture.sheets().count == count)
        }
        let sheet = try #require(fixture.sheets().last)
        func fields(in view: NSView) -> [String] {
            ((view as? NSTextField).map { [$0.stringValue] } ?? []) + view.subviews.flatMap { fields(in: $0) }
        }
        let texts = fields(in: sheet.view)
        #expect(texts.contains("sftp://attic.local:2222") && texts.contains("Attic"))
        #expect(await fixture.mounts.addresses.isEmpty)
        #expect(fixture.environment.services.remote.servers.all.isEmpty)
        #expect(fixture.window.location == fixture.files.url("home").standardizedFileURL)
    }

    @Test(arguments: [1, 2])
    func aServerYouSavedOpensUnlessSeveralLoginsMatch(logins: Int) async throws {
        let fixture = try fixture()
        defer { fixture.close() }
        let store = fixture.environment.services.remote.servers
        try store.save(RemoteServer(id: UUID().uuidString, kind: .sftp, name: "Elsewhere", host: "attic.local", user: "ann", port: 22))
        for number in 1...logins {
            try store.save(RemoteServer(id: UUID().uuidString, kind: .sftp, name: "Attic \(number)", host: "Attic.local", user: "user\(number)", port: 2222))
        }
        let work = try fixture.open(Self.login)
        await fixture.network.waitForResolutions(1)
        fixture.network.finish(0, Result { try Self.login.resolved(host: "attic.local.", port: 2222) })
        await work.value
        await fixture.window.pane.opening.task?.value
        // The environment's connector refuses every login, which names the server that was opened.
        #expect(fixture.alerts() == (logins == 1 ? ["Couldn’t connect to “Attic 1”"] : []))
        #expect(fixture.sheets().count == (logins == 1 ? 0 : 1))
    }

    @Test func aServerThatLeftOrRefusedKeepsTheFolderAndCanBeClickedAgain() async throws {
        let fixture = try fixture()
        defer { fixture.close() }
        let gone = try fixture.open(Self.share)
        await fixture.network.waitForResolutions(1)
        fixture.network.finish(0, .failure(POSIXError(.ENOENT)))
        await gone.value
        #expect(fixture.alerts() == ["Couldn’t connect to “Studio”"])
        let refused = try fixture.open(Self.share)
        await fixture.network.waitForResolutions(2)
        fixture.network.finish(1, Result { try Self.share.resolved(host: "studio.local.", port: 445) })
        await fixture.mounts.waitForStarts(1)
        await fixture.mounts.finish(0, .failure(.init(message: "Refused")))
        await refused.value
        #expect(fixture.alerts().count == 2)
        let cancelled = try fixture.open(Self.share)
        await fixture.network.waitForResolutions(3)
        fixture.network.finish(2, Result { try Self.share.resolved(host: "studio.local.", port: 445) })
        await fixture.mounts.waitForStarts(2)
        await fixture.mounts.finish(1, nil)
        await cancelled.value
        #expect(fixture.alerts().count == 2)
        #expect(fixture.window.location == fixture.files.url("home").standardizedFileURL)
    }

    @Test func leavingOrChoosingAnotherServerDropsTheFirst() async throws {
        let fixture = try fixture()
        defer { fixture.close() }
        let window = fixture.window
        let first = window.openNearby(Self.login)
        await fixture.network.waitForResolutions(1)
        window.navigate(to: fixture.files.url("other"))
        await first.value
        #expect(first.isCancelled && fixture.network.stops == 1)
        let second = window.openNearby(Self.share)
        await fixture.network.waitForResolutions(2)
        window.window?.close()
        await second.value
        #expect(second.isCancelled && fixture.sheets().isEmpty && fixture.alerts().isEmpty)
        #expect(await fixture.mounts.addresses.isEmpty)
    }
}
