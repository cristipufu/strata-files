import Testing
@testable import Strata

@MainActor struct ReadCallbacksTests {
    @Test func invalidationDuringDeliveryEndsEveryCallerOnceAndLeavesTheNextRequestAlone() {
        let callbacks = ReadCallbacks<String, Int>()
        var received: [Int] = [], completed: [Int] = []
        for id in 1...4 {
            callbacks.add(id, for: "a", finished: { completed.append(id) }) { value in
                received.append(value)
                callbacks.finish("a", with: nil)
                callbacks.add(5, for: "a", finished: { completed.append(5) }) { received.append($0) }
            }
        }
        callbacks.add(6, for: "b", finished: { completed.append(6) }) { received.append($0) }
        callbacks.finish("a", with: 11)
        #expect(received == [11] && completed.sorted() == [1, 2, 3, 4])
        callbacks.finish("a", with: 22)
        callbacks.finish("b", with: 33)
        #expect(received == [11, 22, 33] && completed.sorted() == Array(1...6))
    }

    @Test func endingMultipleSizesDoesNotConsumeNewRequestsMadeByTheirCompletions() {
        let callbacks = ReadCallbacks<String, Int>()
        var received: [Int] = [], completed: [String] = []
        for (index, key) in ["small", "large"].enumerated() {
            callbacks.add(index, for: key, finished: {
                completed.append(key)
                let other = key == "small" ? "large" : "small"
                callbacks.add(index + 2, for: other) { received.append($0) }
            }) { _ in Issue.record("Invalidated read was delivered") }
        }
        callbacks.invalidate(["small", "large"])
        #expect(completed.sorted() == ["large", "small"] && received.isEmpty)
        callbacks.finish("small", with: 11)
        callbacks.finish("large", with: 22)
        #expect(received == [11, 22])
    }

    @Test func cancellationCanStillWithdrawAFinishCallbackDuringInvalidation() {
        let callbacks = ReadCallbacks<String, Int>()
        var completed = 0
        for id in 1...4 {
            callbacks.add(id, for: "a", finished: {
                completed += 1
                for other in 1...4 { _ = callbacks.cancel(other, for: "a") }
            }) { _ in Issue.record("Invalidated read was delivered") }
        }
        callbacks.invalidate(["a"])
        #expect(completed == 1)
    }

    @Test func onlyTheLastLiveTicketCanCancelSharedWork() {
        let callbacks = ReadCallbacks<String, Int>()
        for id in 1...2 {
            callbacks.add(id, for: "a", finished: { Issue.record("Cancelled ticket finished") }) { _ in
                Issue.record("Cancelled ticket received a value")
            }
        }
        #expect(!callbacks.cancel(1, for: "a"))
        #expect(!callbacks.cancel(1, for: "a"))
        #expect(callbacks.cancel(2, for: "a"))
        #expect(!callbacks.cancel(2, for: "a"))
        callbacks.finish("a", with: 1)
    }
}
