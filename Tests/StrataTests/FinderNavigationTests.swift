import AppKit
import Testing
@testable import Strata
@testable import StrataAI
@testable import StrataConnections
@testable import StrataDev
@testable import StrataFiles
@testable import StrataQueue
@testable import StrataModel
@testable import StrataSearch

struct FinderNavigationTests {
    let testEnvironment: IndependentEnvironment

    init() throws { testEnvironment = try IndependentEnvironment() }

    @Test func commandUpOpensTheParentAndSelectsTheFolderInTheOwningPane() async throws {
        for mode in BrowserViewMode.ordered {
            for paneIndex in 0...1 {
                try await checkCommandUp(mode: mode, paneIndex: paneIndex)
            }
        }
    }

    @Test func commandUpFromAMountedVolumeShowsComputerAndSelectsTheVolume() async throws {
        _ = NSApplication.shared
        let tree = try TestTree("Disk/file.txt", "Share/", "Other/")
        let disk = tree.url("Disk")
        let share = tree.url("Share")
        let environment = try IndependentEnvironment(readPlaces: { _ in
            PlaceChecks.Snapshot(volumes: [
                Place(title: "Disk", url: disk, symbol: "externaldrive"),
                Place(title: "Share", url: share, symbol: "network"),
            ])
        })
        let services = environment.services
        services.places.refresh()
        await services.places.task?.value
        let controller = BrowserWindowController(location: disk, secondPane: tree.url("Other"), services: services)
        controller.split.splitView.autosaveName = nil
        let window = try #require(controller.window)
        window.setFrameAutosaveName("")
        defer { window.contentViewController = nil }
        let pane = controller.pane
        let other = try #require(controller.panes.first { $0 !== pane })
        await pane.browser.directoryReads.task?.value
        let otherDestination = other.destination

        controller.goToEnclosingFolder(nil)
        #expect(pane.destination == .computer)
        #expect(Set(pane.browser.topLevelEntries.map(\.fileViewKey)) == [disk.fileViewKey, share.fileViewKey])
        #expect(pane.browser.topLevelEntries.allSatisfy { $0.isVolume })
        #expect(pane.browser.selectedURLs.map(\.fileViewKey) == [disk.fileViewKey])
        #expect(other.destination == otherDestination)

        controller.goToEnclosingFolder(nil)
        #expect(pane.destination == .computer)
        controller.goBack(nil)
        await pane.browser.directoryReads.task?.value
        #expect(pane.displayedFolder?.fileViewKey == disk.fileViewKey)
        controller.goForward(nil)
        #expect(pane.destination == .computer)
        #expect(pane.browser.selectedURLs.map(\.fileViewKey) == [disk.fileViewKey])

        pane.browser.select([share])
        pane.browser.openSelection(nil)
        await pane.browser.directoryReads.task?.value
        #expect(pane.displayedFolder?.fileViewKey == share.fileViewKey)
    }

    private func checkCommandUp(mode: BrowserViewMode, paneIndex: Int) async throws {
        _ = NSApplication.shared
        let tree = try TestTree("left/child/item.txt", "left/sibling.txt", "right/child/item.txt", "right/sibling.txt", "late/")
        let before = tree.snapshot()
        let services = BrowserServices.configured(transfers: testEnvironment.services.transfers, visits: testEnvironment.services.visits, windows: .headless,
                                                  remote: testEnvironment.services.remote, containers: testEnvironment.services.containers, containerStore: testEnvironment.services.containerStore, clipboard: testEnvironment.services.clipboard)
        let controller = BrowserWindowController(location: tree.url(mode == .columns ? "left" : "left/child"),
                                                  secondPane: tree.url(mode == .columns ? "right" : "right/child"), services: services)
        controller.split.splitView.autosaveName = nil
        let window = try #require(controller.window)
        window.setFrameAutosaveName("")
        defer { window.contentViewController = nil }
        for pane in controller.panes { await pane.browser.directoryReads.task?.value }
        let pane = controller.panes[paneIndex]
        let other = controller.panes[1 - paneIndex]
        let otherLocation = other.location
        let origin = tree.url(paneIndex == 0 ? "left/child" : "right/child")
        let parent = origin.deletingLastPathComponent()
        pane.browser.setMode(mode, remember: false)
        if mode == .columns {
            pane.browser.select([origin.appending(path: "item.txt")])
            let column = try #require(columns(in: pane.browser.columns.view).first {
                $0.folder.standardizedFileURL.fileViewKey == origin.standardizedFileURL.fileViewKey
            })
            await column.directoryReads.task?.value
            window.makeFirstResponder(column.tableView)
        } else {
            window.makeFirstResponder(pane.browser.focusView)
        }
        try #require(controller.browser === pane.browser)

        let command = StrataCommand.goToEnclosingFolder
        #expect(command.key == String(UnicodeScalar(NSUpArrowFunctionKey)!))
        #expect(command.modifiers == .command)
        let menu = NSMenu()
        menu.addItem(command.menuItem(target: controller))
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                                                timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                characters: command.key, charactersIgnoringModifiers: command.key,
                                                isARepeat: false, keyCode: 126))
        let (held, release) = AsyncStream<Void>.makeStream()
        let late = tree.url("late")
        let opening = controller.openFolder(operation: {
            for await _ in held { }
            return late
        }, failed: { _ in Issue.record("A cancelled folder open must not present an error") })
        #expect(menu.performKeyEquivalent(with: event))
        await pane.browser.directoryReads.task?.value
        release.finish()
        await opening.value
        #expect(pane.location.standardizedFileURL.fileViewKey == parent.standardizedFileURL.fileViewKey)
        #expect(pane.browser.selectedURLs.map { $0.standardizedFileURL.fileViewKey } == [origin.standardizedFileURL.fileViewKey])
        #expect(other.location == otherLocation)
        if mode == .columns {
            #expect(pane.browser.columns.activeDirectory?.standardizedFileURL.fileViewKey == parent.standardizedFileURL.fileViewKey)
        }
        #expect(menu.performKeyEquivalent(with: event))
        await pane.browser.directoryReads.task?.value
        #expect(pane.location.standardizedFileURL.fileViewKey == parent.deletingLastPathComponent().standardizedFileURL.fileViewKey)
        #expect(pane.browser.selectedURLs.map { $0.standardizedFileURL.fileViewKey } == [parent.standardizedFileURL.fileViewKey])
        #expect(other.location == otherLocation)
        #expect(!window.isVisible)
        #expect(tree.snapshot() == before)
    }

    private func columns(in view: NSView) -> [ColumnPane] {
        (view as? ColumnPane).map { [$0] } ?? view.subviews.flatMap { columns(in: $0) }
    }
}
