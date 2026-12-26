@testable import Strata

/// A Bonjour browser whose servers and resolutions the test decides. Nothing reaches the network.
@MainActor final class ControlledNearbyServers: NearbyBrowsing {
    var thisComputer: String?
    private(set) var starts = 0, stops = 0
    private(set) var resolved: [NearbyServer] = []
    private var update: (([NearbyServer]) -> Void)?
    private var failed: ((Error) -> Void)?
    private var pending: [Int: (Result<NearbyServer.Endpoint, Error>) -> Void] = [:]
    private var waiting: (count: Int, resume: CheckedContinuation<Void, Never>)?
    var isBrowsing: Bool { update != nil }

    func start(update: @escaping ([NearbyServer]) -> Void, failed: @escaping (Error) -> Void) {
        starts += 1
        self.update = update
        self.failed = failed
    }

    func find(_ servers: [NearbyServer]) { update?(servers) }
    func fail(_ error: Error) { failed?(error) }

    func resolve(_ server: NearbyServer, completion: @escaping (Result<NearbyServer.Endpoint, Error>) -> Void) {
        pending[resolved.count] = completion
        resolved.append(server)
        if let waiting, resolved.count >= waiting.count {
            self.waiting = nil
            waiting.resume.resume()
        }
    }

    func waitForResolutions(_ count: Int) async {
        guard resolved.count < count else { return }
        await withCheckedContinuation { waiting = (count, $0) }
    }

    func finish(_ index: Int, _ result: Result<NearbyServer.Endpoint, Error>) {
        pending.removeValue(forKey: index)?(result)
    }

    func stop() {
        stops += 1
        update = nil
        failed = nil
        let ended = pending.values
        pending = [:]
        for end in ended { end(.failure(CancellationError())) }
    }
}
