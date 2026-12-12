import AppKit
import Testing
@testable import Strata

/// Call the handler registered in this test process. A synchronous send to ourselves would block the main actor
/// that needs to resume the event. No application is launched, and no Automation permission is requested.
@MainActor struct ScriptReplyTests {
    private typealias Descriptor = NSAppleEventDescriptor

    private struct Exchange {
        let event: Descriptor
        let reply: Descriptor
    }

    @Test(.timeLimit(.minutes(1))) func registeredCommandsFillTheirOwnSuspendedReplies() async throws {
        let fixture = try NavigationFixture()
        defer { fixture.close() }
        let owner = fixture.delegate.openWindow(at: fixture.tree.url("one"))
        await fixture.settle()
        fixture.delegate.registerScriptingHandlers()
        defer {
            for event in BrowserScript.Event.allCases {
                NSAppleEventManager.shared().removeEventHandler(forEventClass: BrowserScript.suite, andEventID: event.id)
            }
        }

        let read = try dispatch(.frontPane)
        let missing = try dispatch(.reveal, path: fixture.tree.url("absent").path)
        let invalid = try dispatch(.open, path: "relative")
        let all = try dispatch(.windows)
        #expect(invalid.reply.paramDescriptor(forKeyword: keyErrorNumber)?.int32Value == -1700)
        let pane = try await answer(read)
        let failure = try await answer(missing)
        let windows = try await answer(all)
        #expect(pane.forKeyword(BrowserScript.code("FlPa"))?.stringValue == owner.location.path)
        #expect(failure.int32Value == -43)
        #expect(windows.numberOfItems == 1)
        #expect(windows.atIndex(1)?.forKeyword(BrowserScript.code("AcIx"))?.int32Value == 1)
        #expect(owner.location.lastPathComponent == "one")
    }

    private func dispatch(_ command: BrowserScript.Event, path: String? = nil) throws -> Exchange {
        var registered: AEEventHandlerUPP?
        var context: UnsafeMutableRawPointer?
        let status = AEGetEventHandler(BrowserScript.suite, command.id, &registered, &context, false)
        try #require(status == noErr)
        let handler = try #require(registered)
        let event = Descriptor(eventClass: BrowserScript.suite, eventID: command.id, targetDescriptor: .currentProcess(),
                               returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        if let path { event.setParam(Descriptor(string: path), forKeyword: keyDirectObject) }
        let reply = Descriptor(eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEAnswer),
                               targetDescriptor: .currentProcess(), returnID: event.returnID, transactionID: event.transactionID)
        var raw = AppleEvent()
        let input = try #require(event.aeDesc)
        try #require(AEDuplicateDesc(reply.aeDesc, &raw) == noErr)
        let result = handler(input, &raw, context)
        let response = Descriptor(aeDescNoCopy: &raw)
        try #require(result == noErr)
        return Exchange(event: event, reply: response)
    }

    private func answer(_ exchange: Exchange) async throws -> Descriptor {
        // The sender owns the original descriptors until AppKit resumes the event.
        defer { withExtendedLifetime(exchange) {} }
        let reply = exchange.reply
        while true {
            if let value = reply.paramDescriptor(forKeyword: keyDirectObject) ?? reply.paramDescriptor(forKeyword: keyErrorNumber) {
                return value
            }
            try Task.checkCancellation()
            await Task.yield()
        }
    }
}
