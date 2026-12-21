import AppKit
import Testing
@testable import Strata
@testable import StrataFiles
@testable import StrataModel

@MainActor struct ShareNavigationTests {
    private final class Fixture {
        let files: TestTree
        let environment: IndependentEnvironment
        let driver = ControlledServerMounts()
        let share: SavedShare
        let window: BrowserWindowController
        var store: NetworkShareStore { environment.services.remote.shares }

        init() throws {
            _ = NSApplication.shared
            files = try TestTree("home/", "other/", "share/", "untouched")
            environment = try IndependentEnvironment(readPlaces: { _ in .init() }, homeFolder: files.url("home"), mounter: driver.mounter)
            let url = try ServerConnection.url(from: "nfs://nas.example.invalid/export").get()
            share = try environment.services.remote.shares.prepare(#require(ShareAddress(url)), name: "Saved", editing: nil).finish()
            window = BrowserWindowController(location: files.url("home"), services: environment.services)
        }

        func close() {
            window.window?.close()
            #expect(files.snapshot() == ["home/", "other/", "share/", "untouched"])
        }
    }

    @Test(arguments: [false, true])
    func cancellingLoginAllowsAnImmediateRetryOnTheSameSidebarRow(folders: Bool) async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let window = fixture.window, sidebar = window.split.sidebar
        let original = window.location
        await window.browser.directoryReads.task?.value
        fixture.environment.preferences.sidebarShowsTree = folders
        let tree = try #require(sidebar.children.compactMap { $0 as? FolderTreeController }.first)
        let outline = try #require((folders ? tree.focusView : sidebar.outline) as? NSOutlineView)
        func selectShare() throws -> Task<Void, Never> {
            let row = try #require((0..<outline.numberOfRows).first { row in
                let item = outline.item(atRow: row)
                return (item as? SidebarItem)?.target == .share(fixture.share) || (item as? FolderNode)?.share == fixture.share
            })
            outline.selectRowIndexes([row], byExtendingSelection: false)
            return try #require(window.pane.opening.task)
        }
        let first = try selectShare()
        await fixture.driver.waitForStarts(1)
        await fixture.driver.finish(0, nil)
        await first.value
        #expect(window.location == original && window.window?.attachedSheet == nil)
        let cancelled = try selectShare()
        await fixture.driver.waitForStarts(2)
        let bar = try #require(window.pane.notices.bar)
        let button = try #require(bar.view.subviews.compactMap { $0 as? NSStackView }.first?.views.compactMap { $0 as? NSButton }.first)
        try #require(button.sendAction(button.action, to: button.target))
        #expect(cancelled.isCancelled)
        let retry = try selectShare()
        await fixture.driver.waitForStarts(3)
        await fixture.driver.finish(1, .success(fixture.files.url("share")))
        await cancelled.value
        #expect(window.location == original && window.pane.opening.request != nil)
        await fixture.driver.finish(2, .success(fixture.files.url("share")))
        await retry.value
        #expect(window.location == fixture.files.url("share").standardizedFileURL)
        #expect(await fixture.driver.addresses == Array(repeating: fixture.share.address.url, count: 3))
    }

    @Test func reconnectStaysInThePaneThatRequestedIt() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let window = fixture.window, original = window.pane
        window.toggleDualPane(at: fixture.files.url("other"))
        let work = window.openShare(fixture.share)
        await fixture.driver.waitForStarts(1)
        window.focusOtherPane(nil)
        let focused = window.pane, location = focused.location
        await fixture.driver.finish(0, .success(fixture.files.url("share")))
        await work.value
        #expect(await fixture.driver.addresses == [fixture.share.address.url])
        #expect(window.pane === focused && focused.location == location)
        #expect(original.location == fixture.files.url("share").standardizedFileURL)
        #expect(original.history.back == [.folder(fixture.files.url("home").standardizedFileURL)])
        #expect(focused.history.back.isEmpty && fixture.store.all == [fixture.share])
        #expect(fixture.environment.services.connectionSettings.recents.isEmpty)
    }

    @Test func replacingAnOpenAndNavigatingAwayRejectLateSuccessAndFailure() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let window = fixture.window, original = window.location
        let old = window.openShare(fixture.share)
        await fixture.driver.waitForStarts(1)
        let current = window.openShare(fixture.share)
        await fixture.driver.waitForStarts(2)
        await fixture.driver.finish(0, .failure(.init(message: "Obsolete")))
        await old.value
        #expect(old.isCancelled && window.pane.opening.request != nil)
        window.navigate(to: fixture.files.url("other"))
        window.navigate(to: original)
        let history = window.pane.history.back
        await fixture.driver.finish(1, .success(fixture.files.url("share")))
        await current.value
        #expect(current.isCancelled && window.location == original && window.pane.history.back == history)
        #expect(await fixture.driver.cancelled == [0: true, 1: true])
        #expect(window.window?.attachedSheet == nil && fixture.store.all == [fixture.share])
    }

    @Test func closureCancelsOnlyTheClosingPanesMount() async throws {
        let fixture = try Fixture()
        defer { fixture.close() }
        let window = fixture.window
        window.toggleDualPane(at: fixture.files.url("other"))
        let leaving = window.openShare(fixture.share)
        await fixture.driver.waitForStarts(1)
        window.focusOtherPane(nil)
        let retained = window.pane
        let staying = window.openShare(fixture.share)
        await fixture.driver.waitForStarts(2)
        window.toggleDualPane(nil)
        #expect(leaving.isCancelled && !staying.isCancelled)
        await fixture.driver.finish(1, .success(fixture.files.url("share")))
        await fixture.driver.finish(0, .success(fixture.files.url("other")))
        await leaving.value
        await staying.value
        #expect(window.pane === retained && retained.location == fixture.files.url("share").standardizedFileURL)
        #expect(await fixture.driver.cancelled == [0: true, 1: false])
        let last = window.openShare(fixture.share)
        await fixture.driver.waitForStarts(3)
        window.window?.close()
        await fixture.driver.finish(2, .failure(.init(message: "Late failure")))
        await last.value
        #expect(last.isCancelled && window.window?.attachedSheet == nil)
    }

    @Test func aRemovedOrEditedShareCannotNavigateOrRecreateItsProfile() async throws {
        for remove in [false, true] {
            let fixture = try Fixture()
            defer { fixture.close() }
            let window = fixture.window, location = window.location
            let work = window.openShare(fixture.share)
            await fixture.driver.waitForStarts(1)
            if remove {
                #expect(fixture.store.forget(fixture.share))
            } else {
                try fixture.store.prepare(fixture.share.address, name: "Revised", editing: fixture.share).finish()
            }
            await fixture.driver.finish(0, .success(fixture.files.url("share")))
            await work.value
            await window.openShare(fixture.share).value
            #expect(await fixture.driver.addresses.count == 1)
            #expect(window.location == location && window.window?.attachedSheet == nil)
            #expect(fixture.store.all.map(\.name) == (remove ? [] : ["Revised"]))
        }
    }
}
