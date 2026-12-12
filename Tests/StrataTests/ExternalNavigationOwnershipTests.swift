import AppKit
import Testing
@testable import Strata
@testable import StrataModel

@MainActor struct ExternalNavigationOwnershipTests {
    private typealias Gate = PreviewReadGate<[ExternalLocation]>

    private func heldOpen(_ fixture: NavigationFixture, gate: Gate) async -> Task<Void, Never> {
        let work = fixture.delegate.openFiles([fixture.tree.url("one")]) { _, _ in try await gate.read() }
        await gate.waitUntilStarted()
        return work
    }

    @Test func focusChangesDoNotRedirectOrRefocusAnOpening() async throws {
        let fixture = try NavigationFixture()
        defer { fixture.close() }
        let tree = fixture.tree, gate = Gate()
        let window = fixture.delegate.openWindow(at: tree.url("last"), secondPane: tree.url("other"))
        await fixture.settle()
        let left = window.panes[0], right = window.panes[1]
        window.activate(left)
        let work = await heldOpen(fixture, gate: gate)
        window.focusTab(right)
        gate.finish(.success([ExternalLocation(folder: tree.url("one"))]))
        await work.value
        await fixture.settle()
        #expect(!work.isCancelled)
        #expect(window.pane === right && fixture.windows.shown.isEmpty)
        #expect(left.location.path == tree.url("one").lexicallyStandardized.path)
        #expect(right.location.path == tree.url("other").lexicallyStandardized.path)
        #expect(fixture.tree.snapshot() == fixture.before)
    }

    enum Interruption: CaseIterable { case cancel, switchTab, navigateBack, close, reveal }

    @Test(arguments: Interruption.allCases)
    func anInterruptedReadCannotChangeAnyWindow(_ interruption: Interruption) async throws {
        let fixture = try NavigationFixture()
        defer { fixture.close() }
        let tree = fixture.tree, gate = Gate()
        let window = fixture.delegate.openWindow(at: tree.url("last"))
        let peer = fixture.delegate.openWindow(at: tree.url("one/two"))
        await fixture.settle()
        let origin = window.pane
        let work = await heldOpen(fixture, gate: gate)
        switch interruption {
        case .cancel: work.cancel()
        case .switchTab:
            _ = window.openPaneTab(at: tree.url("other"))
            window.focusTab(origin)
        case .navigateBack:
            window.navigate(to: tree.url("other"))
            window.goBack(nil)
        case .close:
            window.close()
        case .reveal:
            await fixture.delegate.revealInStrata([tree.url("other/note.txt")]).value
        }
        let shown = fixture.windows.shown
        #expect(work.isCancelled)
        gate.finish(.success([ExternalLocation(folder: tree.url("one"))]))
        await work.value
        await fixture.settle()

        let expected = interruption == .reveal ? "other" : "last"
        #expect(origin.location.path == tree.url(expected).lexicallyStandardized.path)
        if interruption == .reveal { #expect(origin.browser.selectedURLs.map(\.lastPathComponent) == ["note.txt"]) }
        #expect(peer.location.path == tree.url("one/two").lexicallyStandardized.path)
        #expect(fixture.controllers.count == 2 && fixture.windows.shown == shown)
        #expect(fixture.tree.snapshot() == fixture.before)
    }

    @Test func differentPanesOwnIndependentRequestsAndFailureLeavesTheOriginalFolderAlone() async throws {
        let fixture = try NavigationFixture()
        defer { fixture.close() }
        let tree = fixture.tree, gate = Gate()
        let window = fixture.delegate.openWindow(at: tree.url("last"), secondPane: tree.url("other"))
        let left = window.panes[0], right = window.panes[1]
        window.activate(left)
        let work = await heldOpen(fixture, gate: gate)
        window.activate(right)
        await fixture.delegate.openFiles([tree.url("one/two")]).value
        #expect(!work.isCancelled)
        gate.finish(.failure(CocoaError(.fileReadNoPermission)))
        await work.value
        #expect(window.pane === right)
        #expect(left.location.path == tree.url("last").lexicallyStandardized.path)
        #expect(right.location.path == tree.url("one/two").lexicallyStandardized.path)
        #expect(fixture.controllers.count == 1)
    }

    @Test func aWindowOpenedAndClosedDuringAFirstReadCannotBeRecreatedByItsLateAnswer() async throws {
        let fixture = try NavigationFixture()
        defer { fixture.close() }
        let gate = Gate()
        let work = await heldOpen(fixture, gate: gate)
        let window = fixture.delegate.openWindow(at: fixture.tree.url("last"))
        window.close()
        gate.finish(.success([ExternalLocation(folder: fixture.tree.url("one"))]))
        await work.value
        #expect(work.isCancelled)
        #expect(fixture.controllers.count == 1 && window.isClosed)
    }

    @Test func aForeignBrowserIsNeitherReusedNorInspectedForItsLayout() async throws {
        let fixture = try NavigationFixture()
        defer { fixture.close() }
        let tree = fixture.tree, peer = try PreviewEnvironment(tree, windows: fixture.windows.boundary)
        let foreign = fixture.delegate.openWindow(at: tree.url("one"), secondPane: tree.url("other"), services: peer.services)
        await fixture.delegate.revealInStrata([tree.url("one/file.txt")]).value
        await fixture.settle()

        try #require(fixture.controllers.count == 2)
        let owned = fixture.controllers[1]
        #expect(!owned.isDualPane && owned.services === fixture.environment.services)
        #expect(owned.browser.selectedURLs.map(\.lastPathComponent) == ["file.txt"])
        #expect(foreign.browser.selectedURLs.isEmpty && foreign.isDualPane)
        #expect(fixture.windows.shown.isEmpty)
    }

    @Test func aBatchCannotCancelANewerOpeningInItsSecondMatchingPane() async throws {
        let fixture = try NavigationFixture()
        defer { fixture.close() }
        let tree = fixture.tree, firstRead = Gate(), secondRead = Gate()
        let window = fixture.delegate.openWindow(at: tree.url("one"), secondPane: tree.url("other"))
        await fixture.settle()
        let left = window.panes[0], right = window.panes[1]
        window.activate(left)
        let urls = [tree.url("one/file.txt"), tree.url("other/note.txt")]
        let locations = try await ExternalLocation.read(urls, action: .reveal)
        var outcome: Result<Void, Error>?
        let first = fixture.delegate.navigate(urls, action: .reveal, reader: { _, _ in try await firstRead.read() }) { outcome = $0 }
        await firstRead.waitUntilStarted()
        window.activate(right)
        let second = await heldOpen(fixture, gate: secondRead)
        firstRead.finish(.success(locations))
        await first.value
        let reply = try #require(outcome)
        #expect(throws: CancellationError.self) { try reply.get() }
        #expect(!second.isCancelled)
        secondRead.finish(.success([ExternalLocation(folder: tree.url("last"))]))
        await second.value
        await fixture.settle()

        #expect(left.browser.selectedURLs.map(\.lastPathComponent) == ["file.txt"])
        #expect(right.location.path == tree.url("last").lexicallyStandardized.path)
        #expect(fixture.controllers.count == 1 && window.pane === right)
    }

    @Test func theFirstOpeningDoesNotRetainTheDelegateOrItsWindowSession() async throws {
        var fixture: NavigationFixture? = try NavigationFixture()
        let gate = Gate()
        weak let delegate = fixture?.delegate
        weak let session = fixture?.environment.services.windowSession
        let work = await heldOpen(try #require(fixture), gate: gate)
        fixture = nil
        #expect(delegate == nil)
        #expect(session == nil)
        #expect(work.isCancelled)
        gate.finish(.failure(CancellationError()))
        await work.value
    }
}
