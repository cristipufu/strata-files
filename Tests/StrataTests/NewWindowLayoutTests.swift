import AppKit
import Testing
@testable import Strata
@testable import StrataModel

/// ⌘N opens a window like the one it's pressed in: two panes if it has two.
@MainActor struct NewWindowLayoutTests {
    private final class Opened {
        var controllers: [BrowserWindowController] = []
        weak var delegate: AppDelegate?
    }

    @Test(arguments: [true, false])
    func aNewWindowHasTwoPanesWhenTheWindowItIsOpenedFromHasTwo(_ dual: Bool) throws {
        let tree = try TestTree("one/", "two/", "three/")
        let opened = Opened()
        var windows = BrowserWindows.headless
        windows.controllers = { [opened] in opened.controllers }
        windows.showNewWindow = { [opened] window, _ in
            if let controller = window.windowController as? BrowserWindowController { opened.controllers.append(controller) }
        }
        windows.present = { [opened] folder, second, placement, frame in
            opened.delegate?.openBrowser(at: folder, secondPane: second, placement: placement, frame: frame)
        }
        let environment = try PreviewEnvironment(tree, reader: DirectoryReader { _, _, _ in [] }, windows: windows)
        environment.preferences.reopenWindows = false
        environment.preferences.newWindowLocation = .custom
        environment.preferences.customWindowFolder = tree.url("three")
        let delegate = AppDelegate(browserServices: environment.services)
        opened.delegate = delegate
        defer {
            for controller in opened.controllers where !controller.isClosed {
                controller.allPanes.forEach { $0.stopBackgroundWork() }
                controller.close()
                controller.window?.contentViewController = nil
            }
        }
        let source = delegate.openWindow(at: tree.url("one"), secondPane: dual ? tree.url("two") : nil)
        try #require(source.isDualPane == dual)

        delegate.newWindow(from: source)

        try #require(opened.controllers.count == 2)
        let new = opened.controllers[1]
        #expect(new.isDualPane == dual)
        #expect(new.location.path == tree.url("three").lexicallyStandardized.path)
        if dual { #expect(new.panes[1].location.path == tree.url("three").lexicallyStandardized.path) }
        #expect(source.isDualPane == dual)
    }

    @Test func withoutAWindowToCopyANewWindowIsASinglePane() throws {
        let tree = try TestTree("three/")
        let opened = Opened()
        var windows = BrowserWindows.headless
        windows.controllers = { [opened] in opened.controllers }
        windows.showNewWindow = { [opened] window, _ in
            if let controller = window.windowController as? BrowserWindowController { opened.controllers.append(controller) }
        }
        windows.present = { [opened] folder, second, placement, frame in
            opened.delegate?.openBrowser(at: folder, secondPane: second, placement: placement, frame: frame)
        }
        let environment = try PreviewEnvironment(tree, reader: DirectoryReader { _, _, _ in [] }, windows: windows)
        environment.preferences.reopenWindows = false
        environment.preferences.newWindowLocation = .custom
        environment.preferences.customWindowFolder = tree.url("three")
        let delegate = AppDelegate(browserServices: environment.services)
        opened.delegate = delegate
        defer {
            for controller in opened.controllers where !controller.isClosed {
                controller.allPanes.forEach { $0.stopBackgroundWork() }
                controller.close()
                controller.window?.contentViewController = nil
            }
        }

        delegate.newWindow(from: nil)

        #expect(opened.controllers.count == 1 && !opened.controllers[0].isDualPane)
    }
}
