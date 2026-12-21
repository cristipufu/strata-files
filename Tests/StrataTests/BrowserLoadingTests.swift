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

struct BrowserLoadingTests {
    private func cache(_ reader: VolumeSpaceReader, roots: [URL] = [], now: @escaping @Sendable () -> Date = Date.init) -> VolumeCapacityCache {
        VolumeCapacityCache(reader: reader, workspace: NotificationCenter(), now: now, mounts: {
            roots.map { MountPoints.Volume(path: $0.path, device: 1, type: 1, isLocal: true) }
        })
    }

    private final class CapacityReads {
        struct Request {
            let folder: URL
            let reply: CheckedContinuation<Int64?, Never>
        }
        var requests: [Request] = []
        var started: CheckedContinuation<Request, Never>?

        var reader: VolumeSpaceReader {
            VolumeSpaceReader(capacity: { folder in
                await self.read(folder).map { VolumeSpace(free: $0) }
            })
        }

        func read(_ folder: URL) async -> Int64? {
            await withCheckedContinuation { reply in
                let request = Request(folder: folder, reply: reply)
                if let waiting = started { started = nil; waiting.resume(returning: request) }
                else { requests.append(request) }
            }
        }
        func next() async -> Request {
            if !requests.isEmpty { return requests.removeFirst() }
            return await withCheckedContinuation { started = $0 }
        }
    }

    private func reload(_ loading: BrowserLoading, capacityChanged: @escaping () -> Void = {}, receive: @escaping @MainActor @Sendable (Result<BrowserLoading.Delivery, Error>) -> Void = { _ in }) {
        loading.reload(showHidden: false, applications: .standard, scrollToTop: false, sortedBy: nil, receive: receive,
                       refreshCapacity: { [weak loading] in loading?.space.refresh(changed: capacityChanged) })
    }

    @Test func freeSpaceRefreshesAreCoalescedAndUseTheInjectedClock() async throws {
        let tree = try TestTree("a/")
        let reads = ControlledDirectoryReads(), capacity = CapacityReads(), clock = TestClock()
        let loading = BrowserLoading(reader: reads.reader,
            volumeSpace: cache(capacity.reader, roots: [tree.url("a")], now: clock.now), now: clock.now)
        var changes = 0
        loading.navigate(to: tree.url("a"), newFolder: true)
        reload(loading, capacityChanged: { changes += 1 })
        let listing = try #require(loading.reads.task)
        try await reads.request(0).finish(.success([]))
        await listing.value
        let firstWork = try #require(loading.space.capacityTask), first = await capacity.next()
        for _ in 0..<1000 { loading.space.refresh { changes += 1 } }
        reload(loading)
        let refresh = try #require(loading.reads.task)
        try await reads.request(1).finish(.success([]))
        await refresh.value
        #expect(loading.space.capacityTask == firstWork && !firstWork.isCancelled)
        #expect(capacity.requests.isEmpty)
        first.reply.resume(returning: 100)
        await firstWork.value
        reload(loading)
        let next = try #require(loading.reads.task)
        try await reads.request(2).finish(.success([]))
        await next.value
        loading.space.refresh { changes += 1 }
        #expect(loading.space.capacityTask == nil)
        clock.advance(by: VolumeCapacityCache.Disk.freshness)
        loading.space.refresh { changes += 1 }
        let unchangedWork = try #require(loading.space.capacityTask), unchanged = await capacity.next()
        unchanged.reply.resume(returning: 100)
        await unchangedWork.value
        #expect(loading.space.value?.free == 100 && changes == 1)
        clock.advance(by: VolumeCapacityCache.Disk.freshness)
        loading.space.refresh { changes += 1 }
        let secondWork = try #require(loading.space.capacityTask), second = await capacity.next()
        second.reply.resume(returning: 200)
        await secondWork.value
        #expect(loading.space.value?.free == 200 && changes == 2)
        #expect(tree.snapshot() == ["a/"])
    }

    @Test func tooltipEstimatesAreRequestedOncePerVolumeAndExpireIncludingUnavailableAnswers() async throws {
        let tree = try TestTree("first/", "second/", "other/")
        let other = tree.url("other")
        let clock = TestClock()
        var requests: [URL] = []
        let estimate: @MainActor (URL) -> Int64? = { folder in
            requests.append(folder)
            if folder != other { return 300 }
            return requests.filter { $0 == other }.count == 1 ? nil : 200
        }
        let space = BrowserVolumeSpace(cache: cache(VolumeSpaceReader(
            capacity: { VolumeSpace(free: 100, volumeID: $0.path == other.path ? "other" : "same") },
            includingReclaimable: { await estimate($0) }), roots: [tree.root, other], now: clock.now), now: clock.now)
        let first = tree.url("first")
        space.show(first)
        space.refresh {}
        await space.capacityTask?.value
        #expect(requests.isEmpty && space.availableIncludingReclaimable == nil)
        space.requestDetails {}
        await space.detailsTask?.value
        #expect(requests == [first] && space.availableIncludingReclaimable == 300)

        space.show(tree.url("second"))
        space.refresh {}
        await space.capacityTask?.value
        #expect(space.availableIncludingReclaimable == 300)
        space.requestDetails {}
        await space.detailsTask?.value
        #expect(requests == [first])

        space.show(other)
        space.requestDetails {}
        await space.detailsTask?.value
        #expect(requests == [first, other] && space.availableIncludingReclaimable == nil)
        space.requestDetails {}
        await space.detailsTask?.value
        #expect(requests == [first, other])
        clock.advance(by: 61)
        space.requestDetails {}
        await space.detailsTask?.value
        #expect(requests == [first, other, other] && space.availableIncludingReclaimable == 200)
    }

    @Test func lateTooltipAnswersCannotUpdateAReplacementFolderOrRetainAClosedPane() async throws {
        let tree = try TestTree("first/", "second/")
        let estimates = CapacityReads()
        var space: BrowserVolumeSpace? = BrowserVolumeSpace(cache: cache(VolumeSpaceReader(
            capacity: { VolumeSpace(free: 100, volumeID: $0.path) },
            includingReclaimable: { await estimates.read($0) }), roots: [tree.url("first"), tree.url("second")]))
        weak let owner = space
        var changed = 0
        space?.show(tree.url("first"))
        space?.refresh {}
        await space?.capacityTask?.value
        space?.requestDetails { changed += 1 }
        let oldTask = try #require(space?.detailsTask)
        let old = await estimates.next()
        for _ in 0..<10 { space?.requestDetails {} }
        #expect(space?.detailsTask == oldTask)

        space?.show(tree.url("second"))
        space?.refresh {}
        await space?.capacityTask?.value
        space?.requestDetails { changed += 1 }
        let currentTask = try #require(space?.detailsTask)
        let current = await estimates.next()
        old.reply.resume(returning: 300)
        await oldTask.value
        #expect(oldTask.isCancelled && space?.availableIncludingReclaimable == nil)
        #expect(space?.detailsTask == currentTask && changed == 0)
        space = nil
        #expect(owner == nil && currentTask.isCancelled)
        current.reply.resume(returning: 400)
        await currentTask.value
        #expect(changed == 0)
    }

    @Test func refreshedFirstLoadsStillStartAtTopAndApplyingBelongsToThePresentation() async throws {
        let tree = try TestTree("a/one.txt", "b/two.txt")
        let reads = ControlledDirectoryReads()
        defer { reads.stop() }
        let loading = BrowserLoading(reader: reads.reader, volumeSpace: cache(VolumeSpaceReader(capacity: { _ in nil })))
        let entry = try #require(FileEntry(url: tree.url("a/one.txt")))
        var delivered: [BrowserLoading.Delivery] = []
        loading.navigate(to: tree.url("a"), newFolder: true)
        #expect(loading.isLoadingFolder && !loading.isLoaded)
        reload(loading, receive: { if let value = try? $0.get() { delivered.append(value) } })
        let first = try #require(loading.reads.task)
        let old = try await reads.request(0)
        reload(loading, receive: { if let value = try? $0.get() { delivered.append(value) } })
        let refresh = try #require(loading.reads.task)
        try await reads.request(1).finish(.success([entry]))
        await refresh.value
        #expect(!loading.isLoadingFolder && !loading.isLoaded)
        #expect(delivered.count == 1 && delivered.first?.fromTop == true)
        #expect(delivered.first?.entries == [entry])
        old.finish(.failure(CocoaError(.fileReadNoPermission)))
        await first.value
        #expect(loading.error == nil && delivered.count == 1)
        loading.applied()
        #expect(loading.isLoaded)
        loading.navigate(to: tree.url("a"), newFolder: false)
        reload(loading, receive: { if let value = try? $0.get() { delivered.append(value) } })
        let same = try #require(loading.reads.task)
        try await reads.request(2).finish(.success([entry]))
        await same.value
        #expect(delivered.last?.fromTop == false)
        loading.navigate(to: tree.url("b"), newFolder: true)
        reload(loading)
        let failed = try #require(loading.reads.task)
        try await reads.request(3).finish(.failure(CocoaError(.fileReadNoPermission)))
        await failed.value
        #expect(loading.isLoaded && !loading.isLoadingFolder && loading.error != nil)
        loading.showResults(loaded: false)
        #expect(!loading.isLoaded && loading.error == nil && !loading.isLoadingFolder)
        loading.showResults()
        #expect(loading.isLoaded)
        #expect(tree.snapshot() == ["a/", "a/one.txt", "b/", "b/two.txt"])
    }

    @Test func freeSpaceBelongsToTheCurrentFolderAndLateReadsCannotClearNewWork() async throws {
        let tree = try TestTree("a/", "b/")
        for oldFirst in [false, true] {
            let reads = ControlledDirectoryReads(), capacity = CapacityReads()
            defer { reads.stop() }
            var changes = 0
            let loading = BrowserLoading(reader: reads.reader, volumeSpace: cache(capacity.reader, roots: [tree.root, tree.url("a"), tree.url("b")]))
            loading.navigate(to: tree.url("a"), newFolder: true)
            reload(loading, capacityChanged: { changes += 1 })
            let first = try #require(loading.reads.task)
            try await reads.request(0).finish(.success([]))
            await first.value
            let oldWork = try #require(loading.space.capacityTask), old = await capacity.next()
            #expect(old.folder.path == tree.url("a").path)
            loading.navigate(to: tree.url("b"), newFolder: true)
            reload(loading, capacityChanged: { changes += 1 })
            let second = try #require(loading.reads.task)
            try await reads.request(1).finish(.success([]))
            await second.value
            let newWork = try #require(loading.space.capacityTask), current = await capacity.next()
            #expect(current.folder.path == tree.url("b").path)
            if oldFirst {
                old.reply.resume(returning: 100)
                await oldWork.value
                #expect(loading.space.value == nil && loading.space.capacityTask != nil)
            }
            current.reply.resume(returning: 200)
            await newWork.value
            if !oldFirst { old.reply.resume(returning: 100); await oldWork.value }
            #expect(loading.space.value?.free == 200 && loading.space.capacityTask == nil && changes == 1)
            loading.navigate(to: tree.url("a"), newFolder: true)
            #expect(loading.space.value == nil)
        }
        #expect(tree.snapshot() == ["a/", "b/"])
    }

    @Test func replacingTheFolderFromItsCompletionDoesNotLaunchObsoleteCapacityWork() async throws {
        let tree = try TestTree("folder/")
        let reads = ControlledDirectoryReads()
        defer { reads.stop() }
        let capacity = CapacityReads()
        let loading = BrowserLoading(reader: reads.reader, volumeSpace: cache(capacity.reader, roots: [tree.root]))
        loading.navigate(to: tree.root, newFolder: true)
        loading.reload(showHidden: false, applications: .standard, scrollToTop: false, sortedBy: nil,
                       receive: { _ in loading.showResults() }, refreshCapacity: { Issue.record("Obsolete footer refresh") })
        let task = try #require(loading.reads.task)
        try await reads.request(0).finish(.success([]))
        await task.value
        let obsolete = loading.space.capacityTask
        #expect(obsolete == nil && loading.reads.task == nil)
        if let obsolete {
            let request = await capacity.next()
            request.reply.resume(returning: nil)
            await obsolete.value
        }
        #expect(tree.snapshot() == ["folder/"])
    }

    @Test func childReadsCoalesceByNodeAndRootRefreshCancelsTheirOwnership() async throws {
        let tree = try TestTree("folder/old.txt", "folder/new.txt")
        let reads = ControlledDirectoryReads()
        defer { reads.stop() }
        let loading = BrowserLoading(reader: reads.reader, volumeSpace: cache(VolumeSpaceReader(capacity: { _ in nil })))
        loading.navigate(to: tree.root, newFolder: true)
        let node = FileNode(entry: try #require(FileEntry(url: tree.url("folder"))))
        let entry = try #require(FileEntry(url: tree.url("folder/new.txt")))
        var deliveries: [[FileEntry]] = []
        let old = loading.loadChildren(of: node, showHidden: true, applications: .standard) { deliveries.append($0) }
        let oldRequest = try await reads.request(0)
        let duplicate = loading.loadChildren(of: node, showHidden: true, applications: .standard) { _ in Issue.record("Duplicate callback") }
        try #require(old == duplicate && oldRequest.showHidden)
        reload(loading)
        let root = try #require(loading.reads.task)
        try await reads.request(1).finish(.success([]))
        await root.value
        try #require(old.isCancelled)
        let new = loading.loadChildren(of: node, showHidden: false, applications: .standard) { deliveries.append($0) }
        let newRequest = try await reads.request(2)
        oldRequest.finish(.success([]))
        await old.value
        let repeated = loading.loadChildren(of: node, showHidden: false, applications: .standard) { _ in Issue.record("Old response cleared new work") }
        #expect(repeated == new && deliveries.isEmpty && !newRequest.showHidden)
        newRequest.finish(.success([entry]))
        await new.value
        #expect(deliveries == [[entry]])
        let replacement = FileNode(entry: node.entry)
        let a = loading.loadChildren(of: node, showHidden: false, applications: .standard) { deliveries.append($0) }
        let b = loading.loadChildren(of: replacement, showHidden: false, applications: .standard) { deliveries.append($0) }
        let ar = try await reads.request(3), br = try await reads.request(4)
        #expect(a != b)
        ar.finish(.failure(CocoaError(.fileReadNoPermission)))
        br.finish(.success([entry]))
        await a.value
        await b.value
        #expect(deliveries.count == 3 && deliveries.first == [entry])
        #expect(deliveries.dropFirst().contains([]) && deliveries.dropFirst().contains([entry]))
        #expect(tree.snapshot() == ["folder/", "folder/new.txt", "folder/old.txt"])
    }

    @Test func retryingAnExpandedFolderReplacesOnlyItsReadAndCollapseCancelsTheRetry() async throws {
        let tree = try TestTree("folder/", "sibling/")
        let reads = ControlledDirectoryReads()
        defer { reads.stop() }
        let loading = BrowserLoading(reader: reads.reader, volumeSpace: cache(VolumeSpaceReader(capacity: { _ in nil })))
        loading.navigate(to: tree.root, newFolder: true)
        let folder = FileNode(entry: try #require(FileEntry(url: tree.url("folder"))))
        let sibling = FileNode(entry: try #require(FileEntry(url: tree.url("sibling"))))
        var delivered: [URL] = []
        func read(_ node: FileNode, retry: Bool = false) -> Task<Void, Never> {
            loading.loadChildren(of: node, showHidden: false, applications: .standard, invalidateCopy: retry) { _ in
                delivered.append(node.url)
            }
        }
        let old = read(folder), other = read(sibling)
        let first = try await reads.request(for: folder.url)
        let peer = try await reads.request(for: sibling.url)
        let retry = read(folder, retry: true)
        try #require(old.isCancelled && !other.isCancelled && old != retry)
        let replacement = try await reads.request(2)
        #expect(replacement.folder == folder.url)
        first.finish(.success([]))
        await old.value
        #expect(retry == read(folder))
        loading.keepChildReads(for: [ObjectIdentifier(sibling)])
        #expect(retry.isCancelled && !other.isCancelled)
        peer.finish(.success([]))
        replacement.finish(.success([]))
        await other.value
        await retry.value
        #expect(delivered == [sibling.url])
    }

    @Test func outstandingCapacityAndChildWorkDoNotRetainTheOwner() async throws {
        let tree = try TestTree("folder/")
        let reads = ControlledDirectoryReads(), capacity = CapacityReads()
        defer { reads.stop() }
        var loading: BrowserLoading? = BrowserLoading(reader: reads.reader, volumeSpace: cache(capacity.reader, roots: [tree.root]))
        weak let owner = loading
        loading?.navigate(to: tree.root, newFolder: true)
        var changes = 0
        reload(try #require(loading), capacityChanged: { changes += 1 })
        let root = try #require(loading?.reads.task)
        try await reads.request(0).finish(.success([]))
        await root.value
        let capacityWork = try #require(loading?.space.capacityTask)
        let capacityRequest = await capacity.next()
        let node = FileNode(entry: try #require(FileEntry(url: tree.url("folder"))))
        let child = try #require(loading).loadChildren(of: node, showHidden: false, applications: .standard) { _ in changes += 1 }
        let childRequest = try await reads.request(1)
        loading = nil
        #expect(owner == nil && capacityWork.isCancelled && child.isCancelled)
        capacityRequest.reply.resume(returning: 456)
        childRequest.finish(.success([]))
        await capacityWork.value
        await child.value
        #expect(changes == 0)
        #expect(tree.snapshot() == ["folder/"])
    }

    @Test func applyingResultsOrReleasingTheOwnerCancelsExpandedReads() async throws {
        let tree = try TestTree("folder/item.txt")
        for action in 0..<4 {
            let reads = ControlledDirectoryReads()
            defer { reads.stop() }
            var loading: BrowserLoading? = BrowserLoading(reader: reads.reader, volumeSpace: cache(VolumeSpaceReader(capacity: { _ in nil })))
            weak let owner = loading
            let node = FileNode(entry: try #require(FileEntry(url: tree.url("folder"))))
            var completions = 0
            let work = try #require(loading).loadChildren(of: node, showHidden: false, applications: .standard) { _ in completions += 1 }
            let request = try await reads.request(0)
            switch action {
            case 0: loading?.applied()
            case 1: loading?.showResults()
            case 2: loading?.showResults(loaded: false)
            default: loading = nil
            }
            request.finish(.success([try #require(FileEntry(url: tree.url("folder/item.txt")))]))
            await work.value
            #expect(completions == 0 && work.isCancelled)
            if action == 3 { #expect(owner == nil) }
        }
        #expect(tree.snapshot() == ["folder/", "folder/item.txt"])
    }
}
