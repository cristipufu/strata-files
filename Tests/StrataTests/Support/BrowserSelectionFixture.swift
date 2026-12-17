import AppKit
import Testing
@testable import Strata
@testable import StrataFiles
@testable import StrataModel
@testable import StrataQueue

@MainActor struct BrowserSelectionFixture {
    let windows = RecordingWindows()
    let environment: IndependentEnvironment
    let browser: BrowserViewController
    let owner: BrowserWindowController

    init(_ folder: URL, other: URL? = nil) async throws {
        environment = try IndependentEnvironment(windows: windows.boundary)
        owner = try windows.open(folder, services: environment.services, second: other)
        browser = owner.browser
        await browser.directoryReads.task?.value
    }

    // Icons and Gallery finish reporting their selection when the native context menu opens.
    func selectionMenu() throws -> NSMenu {
        guard let collection = browser.focusView as? NSCollectionView else { return browser.contextMenu() }
        browser.view.layoutSubtreeIfNeeded()
        let path = try #require(collection.selectionIndexPaths.first)
        let cell = try #require(collection.item(at: path))
        let rect = (cell as? GridItem)?.itemView.iconBoxRect ?? cell.view.bounds
        let point = cell.view.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
        let window = try #require(owner.window)
        let click = try #require(NSEvent.mouseEvent(with: .rightMouseDown, location: point, modifierFlags: [],
                                                    timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                    eventNumber: 0, clickCount: 1, pressure: 1))
        return try #require(collection.menu(for: click))
    }

    var history: OperationLog { environment.services.transfers.history }
}
