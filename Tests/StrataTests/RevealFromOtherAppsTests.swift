import AppKit
import Testing
@testable import Strata
@testable import StrataModel

/// "Reveal in Finder" from another app: Strata has no key window then, but it has windows.
@MainActor struct RevealFromOtherAppsTests {
    private final class Fixture {
        let tree: TestTree
        let before: [String]
        let environment: PreviewEnvironment
        let delegate: AppDelegate
        let windows: [BrowserWindowController]
        private let shown: Shown

        private final class Shown {
            var controllers: [BrowserWindowController] = []
            weak var delegate: AppDelegate?
        }

        var controllers: [BrowserWindowController] { shown.controllers }

        init(previousSession: Workspace? = nil) throws {
            tree = try TestTree("one/file.txt", "one/two/", "other/note.txt", "last/")
            let shown = Shown()
            self.shown = shown
            var boundary = BrowserWindows.headless
            boundary.controllers = { [shown] in shown.controllers }
            boundary.showNewWindow = { window, _ in
                guard let controller = window.windowController as? BrowserWindowController else { return }
                shown.controllers.append(controller)
            }
            boundary.present = { [shown] folder, second, placement, frame in
                shown.delegate?.openBrowser(at: folder, secondPane: second, placement: placement, frame: frame)
            }
            environment = try PreviewEnvironment(tree, reader: DirectoryReader { _, _, _ in [] }, windows: boundary)
            before = tree.snapshot()
            environment.preferences.reopenWindows = false
            if let previousSession {
                environment.defaults.set(SessionStorage.encode([previousSession]), forKey: "lastSession")
            }
            delegate = AppDelegate(browserServices: environment.services)
            shown.delegate = delegate
            windows = []
        }

        func close() {
            for controller in controllers where !controller.isClosed {
                controller.allPanes.forEach { $0.stopBackgroundWork() }
                controller.close()
                controller.window?.contentViewController = nil
            }
        }
    }

    private func session(panes: [String], selected: Int? = nil) -> Workspace {
        Workspace(name: "", tabs: [panes], selectedTab: selected)
    }

    @Test func aRevealUsesTheWindowThatIsOpenEvenWithoutAKeyWindow() async throws {
        let fixture = try Fixture()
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
        let fixture = try Fixture(previousSession: session(panes: ["/last", "/other"]))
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
            let fixture = try Fixture(previousSession: previous)
            defer { fixture.close() }

            await fixture.delegate.revealInStrata([fixture.tree.url("one/file.txt")]).value

            let opened = try #require(fixture.controllers.first)
            #expect(fixture.controllers.count == 1 && !opened.isDualPane)
        }
    }

    @Test func theLastWindowsTabShownDecidesTheLayout() async throws {
        let fixture = try Fixture(previousSession: Workspace(name: "", tabs: [["/last", "/other"], ["/last"]], selectedTab: 1))
        defer { fixture.close() }
        #expect(await fixture.environment.services.windowSession.lastWindowHadTwoPanes() == false)
    }

    @Test func foldersInSeveralPlacesEachShowAndTheFirstUsesTheOpenWindow() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let open = fixture.delegate.openWindow(at: fixture.tree.url("last"))

        await fixture.delegate.revealInStrata([fixture.tree.url("one/file.txt"), fixture.tree.url("other/note.txt")]).value

        #expect(fixture.controllers.count == 2)
        #expect(open.location.path == fixture.tree.url("one").lexicallyStandardized.path)
        #expect(fixture.controllers[1].location.path == fixture.tree.url("other").lexicallyStandardized.path)
    }

    @Test func filesAndFoldersOpenedWithStrataUseTheOpenWindowToo() async throws {
        let fixture = try Fixture()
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
        let fixture = try Fixture(previousSession: session(panes: ["/last", "/other"]))
        defer { fixture.close() }

        await fixture.delegate.openFiles([fixture.tree.url("one/two")]).value

        let opened = try #require(fixture.controllers.first)
        #expect(fixture.controllers.count == 1 && opened.isDualPane)
        #expect(opened.location.path == fixture.tree.url("one/two").lexicallyStandardized.path)
    }
}
