import AppKit
import Testing
@testable import Strata
@testable import StrataActions
@testable import StrataQueue
@testable import StrataFiles

@MainActor struct CustomActionJobTests {
    private func job(_ runner: ActionRunner) throws -> CustomActionJob {
        let invocation = try ActionInvocation(target: .tool(ActionFixtures.tool), paths: ["/a", "/b"])
        return CustomActionJob(name: "Action", symbol: "play.circle", invocation: invocation, runner: runner)
    }

    @Test func aStopFromTheFirstCallbackAndACancelBeforeStartingNeverInvokeTheRunner() async throws {
        let environment = try IndependentEnvironment(), recording = RecordingActions()
        let queue = environment.services.transfers
        let first = try job(recording.runner)
        var finished = 0
        first.onFinish = { _ in finished += 1 }
        first.onChange = { $0.cancel() }
        first.start(on: queue)
        await first.finished()
        #expect(first.state == .cancelled && finished == 1)
        #expect(first.onFinish == nil && first.onChange == nil)
        let second = try job(recording.runner)
        second.cancel()
        queue.add(second)
        second.start(on: queue)
        await second.finished()
        #expect(second.state == .cancelled && queue.jobs.isEmpty)
        #expect(await recording.calls.isEmpty)
    }

    @Test func queueStopWinsOverALateSuccessAndDoesNotAffectAnotherJob() async throws {
        let environment = try IndependentEnvironment(), recording = RecordingActions()
        let queue = environment.services.transfers
        let gate = PreviewReadGate<ActionReport>()
        let stopped = try job(ActionRunner { _ in try await gate.read() })
        let other = try job(recording.runner)
        var finished = 0
        stopped.onFinish = { _ in finished += 1 }
        queue.add(stopped)
        await gate.waitUntilStarted()
        #expect(stopped.state == .running && stopped.canCancel && stopped.fractionCompleted == nil)
        #expect(!stopped.canPause && !stopped.canResume && !stopped.canRetry)
        stopped.cancel()
        await gate.waitUntilCancelled()
        queue.add(other)
        await other.finished()
        gate.finish(.success(ActionReport(details: "late")))
        await stopped.finished()
        stopped.cancel()
        stopped.retryFailed()
        queue.add(stopped)
        #expect(stopped.state == .cancelled && stopped.details == nil && stopped.failureSummary == nil)
        #expect(finished == 1 && stopped.onChange == nil && stopped.onFinish == nil)
        #expect(other.state == .finished && other.details == "Finished" && other.revealDestination == nil)
        #expect(await recording.calls.count == 1)
        #expect(queue.jobs.count == 2 && queue.history.entries.isEmpty)
        queue.clearFinished()
        #expect(queue.jobs.isEmpty)
    }

    @Test func failuresAndTimeoutsAreTerminalAndCannotInventADestinationOrRetry() async throws {
        let environment = try IndependentEnvironment()
        let queue = environment.services.transfers
        for failure in [ActionError.timedOut, .exit(23), .signal(9), .tool] {
            let item = try job(ActionRunner { _ in ActionReport(failure: failure, details: "Partial output") })
            queue.add(item)
            await item.finished()
            #expect(item.state == .failed && item.failureSummary == failure.localizedDescription)
            #expect(item.createdItems.isEmpty && item.revealDestination == nil)
            #expect(!item.canCancel && !item.canRetry && item.details == "Partial output")
            item.resume()
            item.retryFailed()
            #expect(item.state == .failed)
        }
        let failed = try job(ActionRunner { _ in throw POSIXError(.ENOENT) })
        queue.add(failed)
        await failed.finished()
        #expect(failed.failureSummary == ActionError.failed.localizedDescription)
        #expect(queue.history.entries.isEmpty)
    }

    @Test func transferRowsExposeOnlyPlainTextAndReleaseTheReportWhenCleared() async throws {
        let environment = try IndependentEnvironment()
        let queue = environment.services.transfers
        let item = try job(ActionRunner { _ in ActionReport(details: "https://example.invalid\n/tmp/output.zip") })
        queue.add(item)
        await item.finished()
        let row = TransferRowView(job: item, detailed: true)
        let buttons = descendants(of: row, matching: NSButton.self)
        let details = try #require(buttons.first { $0.identifier?.rawValue == "info.circle" })
        #expect(!details.isHidden)
        #expect(buttons.first(where: { $0.identifier?.rawValue == "magnifyingglass.circle.fill" })?.isHidden == true)
        details.performClick(nil)
        let text = try #require(descendants(of: row, matching: NSTextView.self).first)
        #expect(text.string == item.details && !text.isRichText && !text.isEditable && !text.isAutomaticLinkDetectionEnabled)
        details.performClick(nil)
        #expect(descendants(of: row, matching: NSTextView.self).isEmpty)
        queue.clearFinished()
        #expect(queue.jobs.isEmpty && item.details == nil)
    }

    @Test func plainTextStaysReadableWhenTheTransfersPopoverIsNarrowerThanTheReviewSheet() throws {
        let output = String(repeating: "A long path with spaces /Folder/Subfolder/Document.pdf\n", count: 40)
        let scroll = PlainTextDetails.scrollView(output)
        let text = try #require(scroll.documentView as? NSTextView)
        for width in [260, 440] {
            scroll.setFrameSize(NSSize(width: width, height: 128))
            scroll.tile()
            scroll.layoutSubtreeIfNeeded()
            #expect(text.frame.width == scroll.contentSize.width)
            #expect(text.frame.height > scroll.contentSize.height)
            #expect(text.string == output)
        }
    }

    @Test func aHiddenPopoverDropsExpandedOutputAndOnlyTheOwningQueueCanDiscardReports() async throws {
        let environment = try IndependentEnvironment(), other = try IndependentEnvironment()
        let queue = environment.services.transfers
        let first = try job(ActionRunner { _ in ActionReport(details: "First result") })
        let second = try job(ActionRunner { _ in ActionReport(details: "Other result") })
        queue.add(first)
        queue.add(second)
        await first.finished()
        await second.finished()
        let popover = TransfersViewController(queue: queue)
        let root = popover.view
        let row = try #require(descendants(of: root, matching: TransferRowView.self).first { $0.job === first })
        let details = try #require(descendants(of: row, matching: NSButton.self).first { $0.identifier?.rawValue == "info.circle" })
        details.performClick(nil)
        #expect(descendants(of: root, matching: NSTextView.self).contains { $0.string == "First result" })
        popover.viewDidDisappear()
        #expect(descendants(of: root, matching: TransferRowView.self).isEmpty)
        other.services.transfers.remove(first)
        #expect(first.details == "First result")
        queue.remove(first)
        #expect(first.details == nil && second.details == "Other result")
        popover.viewWillAppear()
        let remaining = descendants(of: root, matching: TransferRowView.self)
        #expect(remaining.count == 1 && remaining.first?.job === second)
        queue.clearFinished()
        #expect(second.details == nil)
    }

    @Test func quitWaitsForTheStoppedActionAndCancelKeepsItRunning() async throws {
        let environment = try IndependentEnvironment()
        let queue = environment.services.transfers
        let gate = PreviewReadGate<ActionReport>()
        let item = try job(ActionRunner { _ in try await gate.read() })
        queue.add(item)
        await gate.waitUntilStarted()
        var replies = 0
        let cancelled = queue.shouldTerminate(confirm: { alert in
            #expect(alert.buttons.first?.keyEquivalent == "" && alert.buttons.last?.keyEquivalent == "\r")
            #expect(alert.informativeText == String(localized: "Quitting stops active jobs. Custom actions may continue elsewhere and their changes can’t be undone."))
            return .alertSecondButtonReturn
        }, reply: { replies += 1 })
        #expect(cancelled == .terminateCancel && item.state == .running)
        let confirmed = queue.shouldTerminate(confirm: { _ in .alertFirstButtonReturn }, reply: { replies += 1 })
        #expect(confirmed == .terminateLater)
        await gate.waitUntilCancelled()
        #expect(replies == 0)
        gate.finish(.success(ActionReport(details: "late")))
        await item.finished()
        for _ in 0..<100 where replies == 0 { await Task.yield() }
        #expect(replies == 1 && item.state == .cancelled && item.details == nil)
        let idle = queue.shouldTerminate(confirm: { _ in Issue.record("Unexpected quit confirmation"); return .cancel },
                                         reply: { replies += 1 })
        #expect(idle == .terminateNow && replies == 1)
    }

    private func descendants<T: NSView>(of view: NSView, matching type: T.Type) -> [T] {
        view.subviews.compactMap { $0 as? T } + view.subviews.flatMap { descendants(of: $0, matching: type) }
    }
}
