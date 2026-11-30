import CoreServices
import Foundation
import Testing
@testable import StrataDev
@testable import StrataSupport

struct FileEventSubscriptionTests {
    enum CreationFailure: CaseIterable {
        case beforeRetainingContext, afterReleasingContext, beforeReleasingContext
    }

    @Test(arguments: CreationFailure.allCases)
    func failedCreationReleasesExactlyTheReferencesTheFrameworkTook(_ failure: CreationFailure) throws {
        var owner: NSObject? = NSObject()
        weak let observed = owner
        var releaseLater: (() -> Void)?
        let subscription = FileEventSubscription(owner: try #require(owner), queue: .main) { pointer in
            let context = pointer.pointee
            if failure != .beforeRetainingContext {
                guard let retained = context.retain?(context.info), let release = context.release else {
                    Issue.record("The framework needs a matched pair of ownership callbacks")
                    return nil
                }
                if failure == .afterReleasingContext { release(retained) }
                else { releaseLater = { release(retained) } }
            }
            return nil
        }
        #expect(subscription == nil && observed != nil)
        owner = nil
        try #require((observed != nil) == (failure == .beforeReleasingContext))
        releaseLater?()
        #expect(observed == nil)
    }

    @Test func aStreamThatCannotStartReleasesItsScheduledStreamAndContext() async throws {
        let tree = try TestTree()
        let released = DispatchSemaphore(value: 0)
        var owner: ReleaseSignal? = ReleaseSignal(released)
        var triedStarting = false
        let subscription = FileEventSubscription(owner: try #require(owner), queue: DispatchQueue(label: "strata.tests.file-events"),
            start: { _ in triedStarting = true; return false }) { context in
                FSEventStreamCreate(nil, { _, _, _, _, _, _ in }, context, [tree.root.path] as CFArray,
                                    FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 1, 0)
            }
        #expect(triedStarting && subscription == nil)
        owner = nil
        #expect(try await TestWork.run { released.wait(timeout: .now() + 5) == .success })
    }

    @Test func theGitWatcherDeliversWorkTreeChangesWithItsOwnCallbackContext() async throws {
        let tree = try TestTree(".git/HEAD")
        let repository = GitRepository(root: tree.root, gitDirectory: tree.url(".git"), isLinked: false, isWorktree: false)
        let filter = await GitEventFilter.read(repository)
        let arrived = DispatchSemaphore(value: 0)
        let watcher = try #require(GitRepoWatcher(repository: repository, filter: filter, snapshot: nil) { arrived.signal() })
        defer { withExtendedLifetime(watcher) {} }
        try tree.add(["changed.txt"])
        #expect(try await TestWork.run { arrived.wait(timeout: .now() + 10) == .success })
        #expect(tree.snapshot() == [".git/", ".git/HEAD", "changed.txt"])
    }

    private nonisolated final class ReleaseSignal {
        let signal: DispatchSemaphore
        init(_ signal: DispatchSemaphore) { self.signal = signal }
        deinit { signal.signal() }
    }
}
