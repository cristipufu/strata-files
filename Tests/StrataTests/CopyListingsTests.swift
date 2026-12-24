import Foundation
import Testing
@testable import Strata
@testable import StrataAI
@testable import StrataConnections
@testable import StrataDev
@testable import StrataFiles
@testable import StrataQueue
@testable import StrataModel
@testable import StrataSearch

struct CopyListingsTests {
    private let instant = Date(timeIntervalSince1970: 1000)
    private func task(_ freshFor: TimeInterval?) -> Task<TimeInterval?, Error> { Task { freshFor } }

    @Test func callersShareOneReadAndFreshnessExpiresAtItsBoundary() async throws {
        var listings = CopyListings(), starts = 0
        let first = try #require(listings.request(for: "/copy/a", now: instant) { starts += 1; return task(10) })
        let joined = try #require(listings.request(for: "/copy/a", now: instant) { starts += 1; return task(999) })
        #expect(starts == 1)
        let fresh = try await first.task.value
        #expect(try await joined.task.value == fresh)
        let retry1 = listings.finish(first, for: "/copy/a", freshFor: fresh, now: instant)
        #expect(!retry1)
        let retry2 = listings.finish(joined, for: "/copy/a", freshFor: fresh, now: instant.addingTimeInterval(5))
        #expect(!retry2)
        #expect(listings.request(for: "/copy/a", now: instant.addingTimeInterval(9)) { starts += 1; return task(10) } == nil)
        let expired = try #require(listings.request(for: "/copy/a", now: instant.addingTimeInterval(10)) { starts += 1; return task(10) })
        #expect(starts == 2)
        _ = try await expired.task.value
    }

    @Test func lateWaitersCannotEraseTheReplacementOrMakeTheirOldResponseFresh() async throws {
        var listings = CopyListings(), starts = 0
        let first = try #require(listings.request(for: "/copy/a", now: instant) { starts += 1; return task(999) })
        let joined = try #require(listings.request(for: "/copy/a", now: instant) { starts += 1; return task(999) })
        listings.invalidate(under: "/copy/a")
        listings.invalidate(under: "/copy/a")
        let oldFresh = try await first.task.value
        let retry3 = listings.finish(first, for: "/copy/a", freshFor: oldFresh, now: instant)
        #expect(retry3)
        let replacement = try #require(listings.request(for: "/copy/a", now: instant) { starts += 1; return task(20) })
        let retry4 = listings.finish(joined, for: "/copy/a", freshFor: oldFresh, now: instant)
        #expect(retry4)
        let stillRunning = try #require(listings.request(for: "/copy/a", now: instant) { starts += 1; return task(999) })
        #expect(starts == 2 && listings.tasks(under: "/copy/a").count == 1)
        let newFresh = try await replacement.task.value
        #expect(try await stillRunning.task.value == newFresh)
        let retry5 = listings.finish(replacement, for: "/copy/a", freshFor: newFresh, now: instant)
        #expect(!retry5)
        let retry6 = listings.finish(joined, for: "/copy/a", freshFor: oldFresh, now: instant.addingTimeInterval(5))
        #expect(!retry6)
        #expect(listings.request(for: "/copy/a", now: instant.addingTimeInterval(19)) { starts += 1; return task(20) } == nil)
        let expired = try #require(listings.request(for: "/copy/a", now: instant.addingTimeInterval(20)) { starts += 1; return task(20) })
        #expect(starts == 3)
        _ = try await expired.task.value
    }

    @Test func invalidationIncludesDescendantsButNeverLookalikesOrOtherCopies() async throws {
        for cached in [false, true] {
            var listings = CopyListings()
            let affected = ["/copy/a", "/copy/a/child", "/copy/a/\u{301}child"]
            let keys = affected + ["/copy/ab", "/copy/a.txt", "/other/a"]
            let requests = try keys.map { key in try #require(listings.request(for: key, now: instant) { task(10) }) }
            if cached {
                for (index, key) in keys.enumerated() {
                    let fresh = try await requests[index].task.value
                    let retry = listings.finish(requests[index], for: key, freshFor: fresh, now: instant)
                    #expect(!retry)
                }
            }
            listings.invalidate(under: "/copy/a")
            for (index, key) in keys.enumerated() {
                if !cached {
                    let fresh = try await requests[index].task.value
                    let retry = listings.finish(requests[index], for: key, freshFor: fresh, now: instant)
                    #expect(retry == affected.contains(key), "\(key)")
                }
                let next = listings.request(for: key, now: instant) { task(10) }
                #expect((next != nil) == affected.contains(key), "\(key), cached: \(cached)")
                if let next { _ = try await next.task.value }
            }
        }
    }

    @Test func forgottenCopiesCannotBeRevivedByOldCompletions() async throws {
        var listings = CopyListings(), starts = 0
        let removed = try #require(listings.request(for: "/copy/a/child", now: instant) { starts += 1; return task(999) })
        let sibling = try #require(listings.request(for: "/copy/ab", now: instant) { starts += 1; return task(10) })
        let pending = listings.tasks(under: "/copy/a")
        #expect(pending.count == 1)
        for work in pending { _ = try await work.value }
        listings.forget(under: "/copy/a")
        #expect(listings.tasks(under: "/copy/a").isEmpty)
        #expect(listings.tasks(under: "/copy/ab").count == 1)
        let retry8 = listings.finish(removed, for: "/copy/a/child", freshFor: 999, now: instant)
        #expect(!retry8)
        let reopened = try #require(listings.request(for: "/copy/a/child", now: instant) { starts += 1; return task(20) })
        let retry9 = listings.finish(removed, for: "/copy/a/child", freshFor: 999, now: instant)
        #expect(retry9)
        #expect(listings.tasks(under: "/copy/a").count == 1 && starts == 3)
        _ = try await reopened.task.value
        let fresh = try await sibling.task.value
        let retry10 = listings.finish(sibling, for: "/copy/ab", freshFor: fresh, now: instant)
        #expect(!retry10)
        #expect(listings.request(for: "/copy/ab", now: instant) { starts += 1; return task(10) } == nil)
    }

    @Test func failedReadsCanRetryAndExpiringAnArchiveDoesNotCancelItsReads() async throws {
        var listings = CopyListings()
        let failed = try #require(listings.request(for: "/copy/a", now: instant) { task(nil) })
        let failure = try await failed.task.value
        let retry11 = listings.finish(failed, for: "/copy/a", freshFor: failure, now: instant)
        #expect(!retry11)
        let retried = try #require(listings.request(for: "/copy/a", now: instant) { task(10) })
        let fresh = try await retried.task.value
        let retry12 = listings.finish(retried, for: "/copy/a", freshFor: fresh, now: instant)
        #expect(!retry12)
        let child = try #require(listings.request(for: "/copy/a/child", now: instant) { task(10) })
        listings.expire(under: "/copy/a")
        let next = try #require(listings.request(for: "/copy/a", now: instant) { task(10) })
        #expect(listings.tasks(under: "/copy/a").count == 2)
        let childFresh = try await child.task.value
        let retry13 = listings.finish(child, for: "/copy/a/child", freshFor: childFresh, now: instant)
        #expect(!retry13)
        _ = try await next.task.value
    }

    @Test func everyWaiterReceivesTheListingFailureAndCanRetry() async throws {
        var listings = CopyListings()
        let first = try #require(listings.request(for: "/copy/a", now: instant) {
            Task { throw POSIXError(.EIO) }
        })
        let joined = try #require(listings.request(for: "/copy/a", now: instant) { task(999) })
        for request in [first, joined] {
            await #expect(throws: POSIXError(.EIO)) { try await request.task.value }
            let repeatRead = listings.finish(request, for: "/copy/a", freshFor: nil, now: instant)
            #expect(!repeatRead)
        }
        let retry = try #require(listings.request(for: "/copy/a", now: instant) { task(10) })
        #expect(try await retry.task.value == 10)
    }

    @Test func containerListingsUseTheSharedInvalidationRulesBeforeReportingFreshness() async throws {
        let tree = try TestTree("untouched.txt"), cache = try TestTree()
        let copies = ContainerCopyStore(root: cache.url("Containers"))
        let engine = ContainerEngine(socket: tree.url("absent-engine.sock").path, name: "Fixture", apiVersion: "1.41")
        let container = ContainerInfo(id: String(repeating: "a", count: 64), name: "fixture", image: "fixture", state: .running,
                                      status: "Up", created: nil, mounts: [], ports: [], compose: nil)
        let top = try copies.prepare(container, on: engine)
        let engineFolder = top.deletingLastPathComponent()
        defer {
            copies.remove(top)
            try? FileManager.default.removeItem(at: engineFolder)
        }
        let before = ListedEntry(name: "before.txt", kind: .file, size: 10, mode: 0o600, modified: nil, linkTarget: "")
        let after = ListedEntry(name: "after.txt", kind: .file, size: 20, mode: 0o600, modified: nil, linkTarget: "")
        let replies = ListingReplies(next: [after])
        defer { Task { await replies.finish([]) } }
        let clock = TestClock()
        let files = ContainerFiles(copies: copies, now: clock.now, readListing: { source, path in
            #expect(source.id == container.id && path == "/")
            let entries = await replies.list()
            if entries == [after] {
                #expect(!FileManager.default.fileExists(atPath: top.appending(path: before.name).path))
            }
            return ContainerListingResult(entries: entries, contents: [:], freshFor: 15)
        })
        let reading = Task { await files.refresh(top) }
        await replies.waitUntilStarted()
        await files.invalidate(top)
        clock.advance(by: 30)
        await replies.finish([before])
        await reading.value
        #expect(await replies.calls == 2)
        #expect(TestTree.listing(of: top) == ["after.txt"])
        #expect(copies.isPlaceholder(top.appending(path: "after.txt")))
        clock.advance(by: 14)
        await files.refresh(top)
        #expect(await replies.calls == 2)
        clock.advance(by: 1)
        await files.refresh(top)
        #expect(await replies.calls == 3)
        clock.advance(by: 15)
        await files.refresh(top)
        #expect(await replies.calls == 4)
        await files.discard(top)
        #expect(!FileManager.default.fileExists(atPath: top.path))
        let reopened = try copies.prepare(container, on: engine)
        await files.refresh(reopened)
        #expect(await replies.calls == 5)
        #expect(TestTree.listing(of: reopened) == ["after.txt"])
        #expect(tree.snapshot() == ["untouched.txt"])
    }

    @Test(arguments: [true, false])
    func discardingAContainerCopyDrainsItsListingBeforeRemovingIt(fails: Bool) async throws {
        let tree = try TestTree("untouched.txt"), cache = try TestTree()
        let copies = ContainerCopyStore(root: cache.url("Containers"))
        let engine = ContainerEngine(socket: tree.url("absent-engine.sock").path, name: "Fixture", apiVersion: "1.41")
        let container = ContainerInfo(id: String(repeating: "b", count: 64), name: "fixture", image: "fixture", state: .running,
                                      status: "Up", created: nil, mounts: [], ports: [], compose: nil)
        let top = try copies.prepare(container, on: engine)
        defer {
            copies.remove(top)
            try? FileManager.default.removeItem(at: top.deletingLastPathComponent())
        }
        let item = ListedEntry(name: "late.txt", kind: .file, size: 10, mode: 0o600, modified: nil, linkTarget: "")
        let replies = ListingReplies(next: [item])
        defer { Task { await replies.finish([]) } }
        let problems = CopyListingProblems(root: copies.root)
        let files = ContainerFiles(copies: copies, readListing: { _, _ in
            let entries = await replies.list()
            if fails { throw CocoaError(.fileReadUnknown) }
            return ContainerListingResult(entries: entries, contents: [:], freshFor: 15)
        })
        let reading = Task { await files.refresh(top) }
        await replies.waitUntilStarted()
        if !fails { await files.invalidate(top) }
        var removed = false
        let removing = Task { await files.discard(top); removed = true }
        while !(await files.closing.contains(top.standardizedFileURL.path)) && !removed { await Task.yield() }
        #expect(!removed)
        await replies.finish([item])
        await reading.value
        await removing.value
        #expect(await replies.calls == 1)
        #expect(problems.count == 0)
        #expect(!FileManager.default.fileExists(atPath: top.path))
        #expect(tree.snapshot() == ["untouched.txt"])
    }

    private actor ListingReplies {
        let next: [ListedEntry]
        private(set) var calls = 0
        private var first: CheckedContinuation<[ListedEntry], Never>?
        private var started: CheckedContinuation<Void, Never>?
        init(next: [ListedEntry]) { self.next = next }
        func waitUntilStarted() async {
            if calls > 0 { return }
            await withCheckedContinuation { started = $0 }
        }
        func finish(_ entries: [ListedEntry]) {
            first?.resume(returning: entries)
            first = nil
        }
        func list() async -> [ListedEntry] {
            calls += 1
            if calls > 1 { return next }
            return await withCheckedContinuation { continuation in
                first = continuation
                started?.resume()
                started = nil
            }
        }
    }
}
