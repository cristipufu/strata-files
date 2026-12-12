import AppKit
import Testing
@testable import Strata
@testable import StrataModel

/// "Reveal in Finder" from another app: Strata has no key window then, but it has windows.
@MainActor struct RevealFromOtherAppsTests {
    private func session(panes: [String], selected: Int? = nil) -> Workspace {
        Workspace(name: "", tabs: [panes], selectedTab: selected)
    }

    @Test func aRevealUsesTheWindowThatIsOpenEvenWithoutAKeyWindow() async throws {
        let fixture = try NavigationFixture()
        defer { fixture.close() }
        let open = fixture.delegate.openWindow(at: fixture.tree.url("last"), secondPane: fixture.tree.url("other"))
        try #require(NSApp.keyWindow == nil || NSApp.keyWindow?.windowController !== open)
        try #require(open.isDualPane)
        let file = fixture.tree.url("one/file.txt")

        await fixture.delegate.revealInStrata([file]).value

        #expect(fixture.controllers.count == 1 && fixture.controllers[0] === open)
        #expect(open.isDualPane)
        #expect(open.location.path == fixture.tree.url("one").lexicallyStandardized.path)
        #expect(open.panes[1].location.path == fixture.tree.url("other").lexicallyStandardized.path)
        #expect(fixture.tree.snapshot() == fixture.before)
    }

    @Test func withNoWindowANewOneKeepsTwoPanesIfTheLastHadTwo() async throws {
        let fixture = try NavigationFixture(previousSession: session(panes: ["/last", "/other"]))
        defer { fixture.close() }

        await fixture.delegate.revealInStrata([fixture.tree.url("one/file.txt")]).value

        let opened = try #require(fixture.controllers.first)
        #expect(fixture.controllers.count == 1)
        #expect(opened.isDualPane)
        #expect(opened.panes[0].location.path == fixture.tree.url("one").lexicallyStandardized.path)
        #expect(fixture.tree.snapshot() == fixture.before)
    }

    @Test func withNoWindowANewOneIsASinglePaneIfTheLastWasOne() async throws {
        for previous in [session(panes: ["/last"]), nil] {
            let fixture = try NavigationFixture(previousSession: previous)
            defer { fixture.close() }

            await fixture.delegate.revealInStrata([fixture.tree.url("one/file.txt")]).value

            let opened = try #require(fixture.controllers.first)
            #expect(fixture.controllers.count == 1 && !opened.isDualPane)
        }
    }

    @Test func theLastWindowsTabShownDecidesTheLayout() async throws {
        let fixture = try NavigationFixture(previousSession: Workspace(name: "", tabs: [["/last", "/other"], ["/last"]], selectedTab: 1))
        defer { fixture.close() }
        #expect(await fixture.environment.services.windowSession.lastWindowHadTwoPanes() == false)
    }

    @Test func foldersInSeveralPlacesEachShowAndTheFirstUsesTheOpenWindow() async throws {
        let fixture = try NavigationFixture()
        defer { fixture.close() }
        let open = fixture.delegate.openWindow(at: fixture.tree.url("last"))

        await fixture.delegate.revealInStrata([fixture.tree.url("one/file.txt"), fixture.tree.url("other/note.txt")]).value

        #expect(fixture.controllers.count == 2)
        #expect(open.location.path == fixture.tree.url("one").lexicallyStandardized.path)
        #expect(fixture.controllers[1].location.path == fixture.tree.url("other").lexicallyStandardized.path)
    }

    @Test func filesAndFoldersOpenedWithStrataUseTheOpenWindowToo() async throws {
        let fixture = try NavigationFixture()
        defer { fixture.close() }
        let open = fixture.delegate.openWindow(at: fixture.tree.url("last"), secondPane: fixture.tree.url("other"))

        await fixture.delegate.openFiles([fixture.tree.url("one/file.txt")]).value
        #expect(fixture.controllers.count == 1 && open.isDualPane)
        #expect(open.location.path == fixture.tree.url("one").lexicallyStandardized.path)

        await fixture.delegate.openFiles([fixture.tree.url("one/two")]).value
        #expect(fixture.controllers.count == 1)
        #expect(open.location.path == fixture.tree.url("one/two").lexicallyStandardized.path)
        #expect(fixture.tree.snapshot() == fixture.before)
    }

    @Test func withNoWindowFilesOpenedWithStrataKeepTwoPanesIfTheLastHadTwo() async throws {
        let fixture = try NavigationFixture(previousSession: session(panes: ["/last", "/other"]))
        defer { fixture.close() }

        await fixture.delegate.openFiles([fixture.tree.url("one/two")]).value

        let opened = try #require(fixture.controllers.first)
        #expect(fixture.controllers.count == 1 && opened.isDualPane)
        #expect(opened.location.path == fixture.tree.url("one/two").lexicallyStandardized.path)
    }

    private func revealEvent(_ direct: NSAppleEventDescriptor) -> NSAppleEventDescriptor {
        let event = NSAppleEventDescriptor(eventClass: AEEventClass(kAEMiscStandards), eventID: AEEventID(kAEMakeObjectsVisible),
                                           targetDescriptor: .currentProcess(), returnID: AEReturnID(kAutoGenerateReturnID),
                                           transactionID: AETransactionID(kAnyTransactionID))
        event.setParam(direct, forKeyword: keyDirectObject)
        return event
    }

    @Test func anEmptyRevealAtLaunchStillShowsTheChosenStartFolder() async throws {
        let fixture = try NavigationFixture()
        defer { fixture.close() }
        fixture.environment.preferences.newWindowLocation = .custom
        fixture.environment.preferences.customWindowFolder = fixture.tree.url("last")
        fixture.delegate.handleReveal(revealEvent(.list()), reply: .record())
        await fixture.delegate.openFirstWindows()
        #expect(fixture.windows.activations == 0)
        #expect(fixture.controllers.count == 1)
        #expect(fixture.controllers.first?.location.path == fixture.tree.url("last").lexicallyStandardized.path)
    }

    @Test(arguments: [true, false])
    func aRevealEventAtLaunchTakesPrecedenceOverRestoration(_ list: Bool) async throws {
        let fixture = try NavigationFixture()
        defer { fixture.close() }
        let tree = fixture.tree
        fixture.environment.preferences.reopenWindows = true
        let saved = Workspace(name: "", tabs: [[tree.url("last").path, tree.url("other").path]])
        fixture.environment.defaults.set(SessionStorage.encode([saved]), forKey: "lastSession")
        let first = NSAppleEventDescriptor(fileURL: tree.url("one/file.txt"))
        let direct = list ? NSAppleEventDescriptor.list() : first
        if list {
            direct.insert(first, at: 0)
            direct.insert(NSAppleEventDescriptor(fileURL: tree.url("one/second.txt")), at: 0)
        }
        fixture.delegate.handleReveal(revealEvent(direct), reply: .record())
        let pending = fixture.environment.services.windowSession.firstOpening.task
        await fixture.delegate.openFirstWindows()
        await pending?.value
        await fixture.settle()

        let owner = try #require(fixture.controllers.first)
        #expect(fixture.controllers.count == 1 && owner.isDualPane)
        #expect(owner.panes.allSatisfy { $0.location.path == tree.url("one").lexicallyStandardized.path })
        #expect(owner.panes[0].browser.selectedURLs.map(\.lastPathComponent).sorted() == (list ? ["file.txt", "second.txt"] : ["file.txt"]))
        #expect(fixture.windows.activations == 1)
    }
}
