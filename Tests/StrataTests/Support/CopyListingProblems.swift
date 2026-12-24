import Foundation
import StrataFiles

/// Count only notices for this fixture's copy store, including any delivered during teardown.
@MainActor final class CopyListingProblems {
    private let received = Counter()
    private let token: any NSObjectProtocol
    var count: Int64 { received.value }

    init(root: URL) {
        let path = root.path
        token = NotificationCenter.default.addObserver(forName: .containerCopyProblem, object: nil, queue: nil) { [received] notice in
            if notice.userInfo?["copyRoot"] as? String == path { received.add(1) }
        }
    }

    isolated deinit { NotificationCenter.default.removeObserver(token) }
}
