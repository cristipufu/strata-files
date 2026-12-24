import AppKit
import Testing
@testable import Strata
@testable import StrataConnections

@MainActor struct BonjourServerTests {
    @Test func pickingAnAdvertisementFillsTheRightProtocolAndPort() throws {
        for type in NearbyServer.Service.allCases {
            let item = NearbyServer(name: "Studio", type: type, domain: "local.")
            let found = try item.resolved(host: "studio.local.", port: 2121)
            #expect(found.name == "Studio" && found.address.hasSuffix("studio.local:2121"))
            switch type {
            case .smb: #expect(found.kind == .share && found.address.hasPrefix("smb://"))
            case .sftp: #expect(found.kind == .sftp && found.address.hasPrefix("sftp://"))
            case .ftp: #expect(found.kind == .ftp && found.protection == .explicit)
            case .ftps: #expect(found.kind == .ftp && found.protection == .implicit)
            }
            #expect(throws: (any Error).self) { try item.resolved(host: "bad/name", port: 21) }
            #expect(throws: (any Error).self) { try item.resolved(host: "studio.local", port: 0) }
        }
    }

    private final class Browser: NearbyBrowsing {
        let thisComputer: String? = nil
        var starts = 0, stops = 0
        var send: (([NearbyServer]) -> Void)?
        func start(update: @escaping ([NearbyServer]) -> Void, failed: @escaping (Error) -> Void) { starts += 1; send = update }
        var resolutions: [(Result<NearbyServer.Endpoint, Error>) -> Void] = []
        func resolve(_ server: NearbyServer, completion: @escaping (Result<NearbyServer.Endpoint, Error>) -> Void) {
            resolutions.append(completion)
        }
        func stop() { stops += 1 }
    }

    @Test func disappearingSelectionAndDismissalDiscardPendingResolutions() throws {
        let browser = Browser()
        let controller = NearbyServersController(browsing: browser, picked: { _ in Issue.record("A stale selection was accepted") })
        func table(in view: NSView) -> NSTableView? {
            if let table = view as? NSTableView { return table }
            return view.subviews.lazy.compactMap { table(in: $0) }.first
        }
        let list = try #require(table(in: controller.view))
        controller.viewWillAppear()
        let item = NearbyServer(name: "Studio", type: .ftps, domain: "local.")
        let result = try item.resolved(host: "studio.local.", port: 990)
        for dismiss in [false, true] {
            browser.send?([item])
            list.selectRowIndexes([0], byExtendingSelection: false)
            let action = try #require(list.doubleAction)
            _ = controller.perform(action)
            let complete = try #require(browser.resolutions.last)
            if dismiss { controller.viewWillDisappear() } else { browser.send?([]) }
            complete(.success(result))
        }
        #expect(browser.resolutions.count == 2 && browser.stops == 1)
    }

    @Test func discoveryStartsOnPresentationAndStopsOnDismissal() {
        let browser = Browser()
        let controller = NearbyServersController(browsing: browser, picked: { _ in Issue.record("No service was chosen") })
        _ = controller.view
        #expect(browser.starts == 0)
        controller.viewWillAppear()
        browser.send?([NearbyServer(name: "Studio", type: .smb, domain: "local.")])
        #expect(browser.starts == 1 && browser.stops == 0 && browser.resolutions.isEmpty)
        controller.viewWillDisappear()
        #expect(browser.stops == 1)
    }

    @Test func aResolutionThatIsStoppedOrReplacedFinishesAsCancelled() async throws {
        let servers = BonjourServers()
        var ends: [String] = []
        func resolve(_ name: String) {
            servers.resolve(NearbyServer(name: name, type: .smb, domain: "example.invalid.")) { result in
                if case .failure(is CancellationError) = result { ends.append(name) }
            }
        }
        resolve("first")
        resolve("second")
        #expect(ends == ["first"])
        servers.stop()
        #expect(ends == ["first", "second"])
        servers.stop()
        #expect(ends.count == 2)
    }

    @Test func cancellingAnOpenStopsItsResolution() async throws {
        let browser = ControlledNearbyServers()
        let studio = NearbyServer(name: "Studio", type: .sftp, domain: "local.")
        let work = Task { try await browser.endpoint(of: studio) }
        await browser.waitForResolutions(1)
        work.cancel()
        await #expect(throws: CancellationError.self) { try await work.value }
        #expect(browser.stops == 1)
    }
}
