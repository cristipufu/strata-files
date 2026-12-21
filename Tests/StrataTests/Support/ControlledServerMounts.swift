import Foundation
@testable import StrataModel

/// Each caller owns an individually releasable request so tests can deliver cancellation
/// and late replies out of order without connecting to a network share.
actor ControlledServerMounts {
    private(set) var addresses: [URL] = []
    private(set) var cancelled: [Int: Bool] = [:]
    private var waiting: [Int: CheckedContinuation<ServerMounter.Result, Never>] = [:]
    private var started: [(Int, CheckedContinuation<Void, Never>)] = []

    func mount(_ url: URL, request: ServerConnection.Request) async -> ServerMounter.Result {
        let index = addresses.count
        addresses.append(url)
        let result = await withCheckedContinuation { continuation in
            waiting[index] = continuation
            let ready = started.filter { $0.0 <= addresses.count }
            started.removeAll { $0.0 <= addresses.count }
            for (_, waiter) in ready { waiter.resume() }
        }
        cancelled[index] = Task.isCancelled
        return result
    }

    func waitForStarts(_ count: Int) async {
        if addresses.count >= count { return }
        await withCheckedContinuation { started.append((count, $0)) }
    }

    func finish(_ index: Int, _ result: ServerMounter.Result) {
        waiting.removeValue(forKey: index)?.resume(returning: result)
    }

    nonisolated var mounter: ServerMounter { ServerMounter { await self.mount($0, request: $1) } }
}
