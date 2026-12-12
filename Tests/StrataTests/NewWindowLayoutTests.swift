import AppKit
import Testing
@testable import Strata
@testable import StrataModel

/// ⌘N opens a window like the one it's pressed in: two panes if it has two.
@MainActor struct NewWindowLayoutTests {
    @Test(arguments: [true, false])
    func aNewWindowHasTwoPanesWhenTheWindowItIsOpenedFromHasTwo(_ dual: Bool) async throws {
        let fixture = try NavigationFixture()
        defer { fixture.close() }
        let tree = fixture.tree, delegate = fixture.delegate
        fixture.environment.preferences.newWindowLocation = .custom
        fixture.environment.preferences.customWindowFolder = tree.url("last")
        let source = delegate.openWindow(at: tree.url("one"), secondPane: dual ? tree.url("other") : nil)
        try #require(source.isDualPane == dual)

        await delegate.newWindow(from: source)?.value

        try #require(fixture.controllers.count == 2)
        let new = fixture.controllers[1]
        #expect(fixture.windows.grouping == [.separate, .separate])
        #expect(new.isDualPane == dual)
        #expect(new.location.path == tree.url("last").lexicallyStandardized.path)
        if dual { #expect(new.panes[1].location.path == tree.url("last").lexicallyStandardized.path) }
        #expect(source.isDualPane == dual)
    }

    @Test func withoutAWindowToCopyANewWindowIsASinglePane() async throws {
        let fixture = try NavigationFixture()
        defer { fixture.close() }
        fixture.environment.preferences.newWindowLocation = .custom
        fixture.environment.preferences.customWindowFolder = fixture.tree.url("last")

        await fixture.delegate.newWindow(from: nil)?.value

        #expect(fixture.controllers.count == 1 && !fixture.controllers[0].isDualPane)
        #expect(fixture.windows.grouping == [.separate])
    }

    @Test func twoNewWindowRequestsBeforeEitherAppearsStillOpenTwoSeparateWindows() async throws {
        let fixture = try NavigationFixture()
        defer { fixture.close() }
        let preferences = fixture.environment.preferences
        preferences.newWindowLocation = .custom
        preferences.customWindowFolder = fixture.tree.url("one")
        let first = fixture.delegate.newWindow(from: nil)
        preferences.customWindowFolder = fixture.tree.url("other")
        let second = fixture.delegate.newWindow(from: nil)
        await first?.value
        await second?.value
        #expect(fixture.controllers.map { $0.location.lastPathComponent } == ["one", "other"])
        #expect(fixture.windows.grouping == [.separate, .separate])
    }

    @Test func theChosenFolderIsCheckedOffTheMainThreadAndAnUnavailableOneFallsBackToHome() async throws {
        let fixture = try NavigationFixture()
        let preferences = fixture.environment.preferences
        preferences.newWindowLocation = .custom
        preferences.customWindowFolder = fixture.tree.url("one")
        let start = WindowStart(services: fixture.environment.services)
        preferences.customWindowFolder = fixture.tree.url("other")
        let location = await start.location { folder in
            #expect(!Thread.isMainThread)
            #expect(folder.lastPathComponent == "one")
            return false
        }
        #expect(location == Places.home)
    }
}
