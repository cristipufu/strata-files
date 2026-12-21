import AppKit
import QuickLookThumbnailing
import os
import Synchronization
import Testing
@testable import Strata
@testable import StrataFiles
@testable import StrataModel

@MainActor struct CloudAvailabilityTests {
    private final class Fixture {
        let environment: IndependentEnvironment
        let cloud: CloudStore
        let services: BrowserServices
        private nonisolated final class State: Sendable {
            let value: Mutex<CloudStatus>
            init(_ status: CloudStatus) { value = Mutex(status) }
        }
        private let state: State

        init(initial: CloudStatus = .cloudOnly, reader: @escaping MediaInfoLoader.Reader = MediaInfoLoader.read,
             generate: FileThumbnails.Generate? = nil, cancel: @escaping (QLThumbnailGenerator.Request) -> Void = { _ in }) throws {
            let environment = try IndependentEnvironment()
            self.environment = environment
            let owner = environment.services
            let state = State(initial)
            let cloud = CloudStore { paths, _ in
                let current = state.value.withLock { $0 }
                return (paths, Dictionary(paths.map { ($0, current) }, uniquingKeysWith: { first, _ in first }))
            }
            self.cloud = cloud
            self.state = state
            let thumbnails = generate.map {
                FileThumbnails(copies: owner.copies, cloud: cloud, containerStore: owner.containerStore, generate: $0, cancel: cancel)
            }
            services = BrowserServices.configured(transfers: owner.transfers, visits: owner.visits, windows: .headless,
                remote: owner.remote, containers: owner.containers, containerStore: owner.containerStore, clipboard: owner.clipboard,
                mediaReader: reader, thumbnails: thumbnails, cloud: cloud)
            services.preferences.showIconPreviews = false
        }

        func set(_ status: CloudStatus, for entry: FileEntry) async {
            state.value.withLock { $0 = status }
            await cloud.load(paths: [entry.locationKey], in: entry.url.deletingLastPathComponent())?.value
        }
    }

    @Test func activeMediaSortingRestartsOnlyForTheOwningPaneAndStopsAtClose() async throws {
        let tree = try TestTree("photo.jpg"), entry = try #require(FileEntry(url: tree.url("photo.jpg")))
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let fixture = try Fixture(reader: { _ in
            reads.withLock { $0 += 1 }
            return MediaInfo(width: 42, height: 24)
        })
        let unrelated = try Fixture()
        let browser = BrowserViewController(services: fixture.services)
        defer { browser.stopBackgroundWork() }
        browser.view.frame = NSRect(x: 0, y: 0, width: 850, height: 530)
        await fixture.set(.cloudOnly, for: entry)
        browser.showResults([entry], total: 1)
        browser.applySort(.width, ascending: true, remember: false)
        browser.select([entry.url])
        await unrelated.set(.downloaded, for: entry)
        await fixture.set(.downloading, for: entry)
        #expect(browser.mediaInfo.tasks.isEmpty && reads.withLock { $0 } == 0)
        await fixture.set(.downloaded, for: entry)
        await browser.mediaInfo.tasks[entry]?.value
        #expect(browser.mediaInfo.cached(entry)?.dimensions == "42 × 24" && reads.withLock { $0 } == 1)
        #expect(browser.selectedURLs == [entry.url])
        await fixture.set(.providerOnly, for: entry)
        await fixture.set(.local, for: entry)
        await browser.mediaInfo.tasks[entry]?.value
        #expect(reads.withLock { $0 } == 2)
        await fixture.set(.cloudOnly, for: entry)
        browser.stopBackgroundWork()
        await fixture.set(.downloaded, for: entry)
        await browser.mediaInfo.tasks[entry]?.value
        #expect(reads.withLock { $0 } == 2 && browser.mediaInfo.tasks.isEmpty)
        #expect(tree.snapshot() == ["photo.jpg"])
    }

    @Test func evictedThumbnailsAndIconDetailsDoNotSurviveOffscreenOrPoisonTheNextRequest() async throws {
        let tree = try TestTree("photo.jpg"), entry = try #require(FileEntry(url: tree.url("photo.jpg")))
        var thumbnails: [FileThumbnails.Completion] = [], cancelled = 0, finished = 0
        let fixture = try Fixture(initial: .downloaded, reader: { _ in MediaInfo(width: 24, height: 18) },
            generate: { _, done in thumbnails.append(done) }, cancel: { _ in cancelled += 1 })
        let images = fixture.services.thumbnails, info = fixture.services.itemInfo
        await fixture.set(.downloaded, for: entry)
        images.request(entry, size: 64, scale: 1, finished: { finished += 1 }) { _ in Issue.record("Unexpected image") }
        _ = info.request(entry, showHidden: false) { _ in }
        await info.tasks.values.first?.value
        #expect(info.immediate(entry, showHidden: false) == "24 × 18")
        let old = try #require(thumbnails.first)
        await fixture.set(.cloudOnly, for: entry)
        #expect(cancelled == 1 && finished == 1)
        await fixture.set(.downloaded, for: entry)
        #expect(info.immediate(entry, showHidden: false) == nil)
        images.request(entry, size: 64, scale: 1, finished: { finished += 1 }) { _ in Issue.record("Unexpected replacement") }
        old(nil, false)
        await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
        #expect(thumbnails.count == 2 && finished == 1 && !images.hasFailed(entry, size: 64, scale: 1))
        await fixture.set(.downloading, for: entry)
        #expect(!images.canThumbnail(entry) && !info.needsLoading(entry))
        #expect(finished == 2 && cancelled == 2)
        #expect(tree.snapshot() == ["photo.jpg"])
    }

    @Test func inspectorAndGalleryShowAnIconUntilTheSameFileIsHere() async throws {
        let tree = try TestTree("photo.jpg"), entry = try #require(FileEntry(url: tree.url("photo.jpg")))
        let fixture = try Fixture(generate: { _, done in done(nil, true) })
        var scheduled: [DispatchWorkItem] = []
        let inspector = InspectorViewController(services: fixture.services, previewScheduler: { scheduled.append($0) },
            makePreview: { _, _ in NSView() })
        inspector.loadViewIfNeeded()
        defer { inspector.stopPreviewing() }
        let item = GalleryThumbnailItem()
        _ = item.view
        let badge = try #require(item.view.subviews.compactMap { $0 as? CloudBadge }.first)
        func show(_ status: CloudStatus) async {
            await fixture.set(status, for: entry)
            inspector.show(entries: [entry], folder: nil, folderSize: { _ in nil }, canMeasure: { _ in false })
            item.configure(entry, size: 64, scale: 2, thumbnails: fixture.services.thumbnails, cloud: status)
        }
        for state: CloudStatus in [.cloudOnly, .downloading, .providerOnly] {
            await show(state)
            #expect(!badge.isHidden && badge.shownLabel == state.label)
            #expect(scheduled.isEmpty && inspector.richPreview == nil && inspector.mediaDetails.task == nil)
        }
        await show(.downloaded)
        #expect(badge.isHidden && badge.shownLabel == nil && item.view.toolTip == entry.displayName)
        try #require(scheduled.last).perform()
        await inspector.previewAvailability.task?.value
        #expect(inspector.richPreview != nil)
        await show(.cloudOnly)
        #expect(inspector.richPreview == nil && !inspector.iconView.isHidden)
        item.prepareForReuse()
        #expect(badge.isHidden && badge.status == nil && item.view.toolTip == nil)
        #expect(tree.snapshot() == ["photo.jpg"])
    }

    @Test func aReplacedOrCancelledPreviewCheckNeverInvokesItsCallback() async throws {
        let tree = try TestTree("a.jpg", "b.jpg")
        let a = try #require(FileEntry(url: tree.url("a.jpg"))), b = try #require(FileEntry(url: tree.url("b.jpg")))
        let first = PreviewReadGate<Bool>(), second = PreviewReadGate<Bool>()
        let owner = PreviewAvailability { entry in
            (try? await (entry == a ? first : second).read()) ?? false
        }
        var shown: [FileEntry] = []
        owner.check(a) { _ in shown.append(a) }
        let old = try #require(owner.task)
        await first.waitUntilStarted()
        owner.check(b) { _ in shown.append(b) }
        let current = try #require(owner.task)
        await second.waitUntilStarted()
        first.finish(.success(true))
        await old.value
        #expect(shown.isEmpty && old.isCancelled && owner.task == current)
        owner.cancel()
        second.finish(.success(true))
        await current.value
        #expect(shown.isEmpty && current.isCancelled && owner.task == nil)
        try FileManager.default.moveItem(at: a.url, to: tree.url("old.jpg"))
        try Data().write(to: a.url)
        #expect(await !PreviewAvailability.isLocal(a))
        #expect(await PreviewAvailability.isLocal(b))
    }
}
