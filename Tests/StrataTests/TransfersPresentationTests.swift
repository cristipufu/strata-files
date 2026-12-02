import AppKit
import Testing
@testable import Strata
@testable import StrataFiles
@testable import StrataQueue

@MainActor struct TransfersPresentationTests {
    @Test func activeQueueStandsOutUntilItFinishesAndOtherWindowsKeepTheirOwnQueue() async throws {
        let files = try TestTree("file", "out/")
        let first = try IndependentEnvironment(), second = try IndependentEnvironment()
        let queue = first.services.transfers
        let other = TransfersToolbarItem(queue: second.services.transfers)
        let toolbar = TransfersToolbarItem(queue: queue)
        #expect(toolbar.isHidden && other.isHidden)
        let job = queue.enqueue([files.url("file")], to: files.url("out"), mode: .copy, undo: nil, conflicts: .keepBoth)
        NotificationCenter.default.post(name: TransferQueue.didChangeNotification, object: queue)
        #expect(!toolbar.isHidden && toolbar.style == .prominent && toolbar.visibilityPriority == .high)
        #expect(other.isHidden)
        await job.finished()
        NotificationCenter.default.post(name: TransferQueue.didChangeNotification, object: queue)
        #expect(toolbar.style == .plain && !toolbar.isHidden)
        queue.clearFinished()
        NotificationCenter.default.post(name: TransferQueue.didChangeNotification, object: queue)
        #expect(toolbar.isHidden)
    }

    @Test func detailWindowResizesAndReleasesItsControllerOnClose() throws {
        let env = try IndependentEnvironment()
        var closed = 0
        weak var controller: NSViewController?
        try autoreleasepool {
            let panel = TransfersPanel(queue: env.services.transfers, reveal: { _ in }, closed: { closed += 1 })
            let window = try #require(panel.window)
            controller = window.contentViewController
            #expect(window.styleMask.contains(.resizable))
            #expect(controller is TransfersViewController)
            #expect(window.title == StrataCommand.showTransfers.title)
            panel.close()
            #expect(closed == 1 && window.contentViewController == nil)
        }
        #expect(controller == nil)
    }
}
