import AppKit
import Testing
@testable import Strata
@testable import StrataFiles
@testable import StrataModel
@testable import StrataSearch
@testable import StrataSupport

@MainActor struct SidebarDiskSpaceTests {
    private final class Samples {
        var requests: [URL] = []
        var free: Int64? = 100
        func read(_ url: URL) -> VolumeSpace? {
            requests.append(url)
            return free.map { VolumeSpace(free: $0) }
        }
        var reader: VolumeSpaceReader {
            VolumeSpaceReader(capacity: { await self.read($0) }, includingReclaimable: { _ in
                Issue.record("Sidebar requested reclaimable space")
                return nil
            })
        }
    }

    private func volume(_ path: String, device: Int32 = 1, local: Bool = true) -> MountPoints.Volume {
        .init(path: path, device: device, type: 1, isLocal: local)
    }

    @Test func visibleDiskRowsShareTheFooterReadAndStopRequestingWhenHidden() async throws {
        let clock = TestClock(), samples = Samples(), workspace = NotificationCenter()
        let root = URL(filePath: "/Volumes/Backup", directoryHint: .isDirectory)
        let cache = VolumeCapacityCache(reader: samples.reader, workspace: workspace, now: clock.now, mounts: { [volume(root.path)] })
        let place = Place(title: "Backup", url: root, symbol: "externaldrive", isEjectable: true)
        let environment = try IndependentEnvironment(folderSizes: { _, _ in Issue.record("Automatic directory walk"); return nil },
            volumeSpace: cache, readPlaces: { _ in PlaceChecks.Snapshot(volumes: [place], folders: [FilePathKey(root.path)]) }, workspaceNotifications: workspace)
        let prefs = environment.preferences, services = environment.services
        #expect(!prefs.sidebarShowsDiskSpace)
        prefs.indexesFiles = false
        prefs.favoritePaths = []
        prefs.sidebarSeparatesDevices = true
        prefs.sidebarSectionOrder = ["devices", "frequent", "locations"]
        services.visits.record(root)
        services.places.refresh()
        await services.places.task?.value
        let first = SidebarViewController(services: services), second = SidebarViewController(services: services)
        let a = FooterTestWindow(hosting: first), b = FooterTestWindow(hosting: second)
        defer { a.close(); b.close(); withExtendedLifetime(environment) {} }
        for window in [a, b] { window.setContentSize(NSSize(width: 260, height: 650)) }
        for sidebar in [first, second] {
            sidebar.view.layoutSubtreeIfNeeded()
            sidebar.refreshDiskSpace()
        }
        try #require(first.outline.visibleRect.height > 0)
        #expect(samples.requests.isEmpty && cache.disk(for: root)?.isObserved != true)
        prefs.sidebarShowsDiskSpace = true
        try #require(cache.disk(for: root)?.isObserved == true)
        let footer = BrowserVolumeSpace(cache: cache)
        footer.show(root.appending(path: "project"))
        footer.refresh {}
        let disk = try #require(cache.disk(for: root))
        await disk.task?.value
        #expect(samples.requests == [root] && footer.value?.free == 100)
        let devices = try #require(first.sections.first { $0.id == "devices" })
        let item = try #require(devices.items.first)
        let row = first.outline.row(forItem: item)
        let cell = try #require(first.outline.view(atColumn: 0, row: row, makeIfNecessary: true) as? SidebarCellView)
        #expect(cell.toolTip == String(localized: "\(Format.bytes(100)) free"))
        let frequent = try #require(first.sections.first { $0.id == "frequent" }?.items.first { $0.url == root })
        #expect(frequent.diskURL == nil)
        let frequentCell = try #require(first.outlineView(first.outline, viewFor: nil, item: frequent) as? SidebarCellView)
        #expect(frequentCell.toolTip != cell.toolTip)

        prefs.sidebarShowsDiskSpace = false
        #expect(cell.toolTip == nil && disk.isObserved)
        clock.advance(by: 60)
        samples.free = 200
        footer.refresh {}
        await disk.task?.value
        #expect(footer.value?.free == 200 && samples.requests.count == 2 && cell.toolTip == nil)
        footer.cancelReads()
        #expect(!disk.isObserved)
        prefs.sidebarShowsDiskSpace = true
        #expect(cell.toolTip == String(localized: "\(Format.bytes(200)) free"))
        first.outline.collapseItem(devices)
        #expect(!disk.isObserved)
        clock.advance(by: 60)
        first.refreshDiskSpace()
        second.refreshDiskSpace()
        cache.refreshObserved(changedPaths: nil)
        #expect(disk.task == nil && samples.requests.count == 2)

        a.unobscured = false
        b.unobscured = false
        first.outline.expandItem(devices)
        first.refreshDiskSpace()
        second.refreshDiskSpace()
        #expect(!disk.isObserved)
        a.unobscured = true
        first.refreshDiskSpace()
        await disk.task?.value
        #expect(samples.requests.count == 3)
        a.setContentSize(NSSize(width: 260, height: 75))
        first.view.layoutSubtreeIfNeeded()
        first.outline.scrollRowToVisible(first.outline.numberOfRows - 1)
        #expect(!disk.isObserved)
        first.outline.scrollRowToVisible(first.outline.row(forItem: item))
        #expect(disk.isObserved && disk.task == nil)
        prefs.hiddenSidebarItems = [SidebarItem.hideKey(forFolder: root)]
        #expect(!disk.isObserved)
        prefs.sidebarShowsTree = true
        prefs.hiddenSidebarItems = []
        first.refreshDiskSpace()
        #expect(!disk.isObserved)
    }

    @Test(arguments: [NSTableView.RowSizeStyle.small, .medium, .large])
    func diskCapacitiesAlignAcrossEjectableAndInternalRows(size: NSTableView.RowSizeStyle) throws {
        let cell = SidebarCellView(frame: NSRect(x: 0, y: 0, width: 180, height: 26))
        cell.rowSizeStyle = size
        cell.configure(title: String(repeating: "Backup ", count: 15), symbol: "externaldrive",
                       ejection: .init(isUnderway: { false }, perform: {}))
        cell.showFreeSpace(VolumeSpace(free: 123_000_000_000))
        cell.layoutSubtreeIfNeeded()
        let labels = cell.subviews.compactMap { $0 as? NSTextField }
        let name = try #require(labels.first { $0.stringValue.hasPrefix("Backup") })
        let free = try #require(labels.first { $0 !== name })
        let button = try #require(cell.subviews.compactMap { $0 as? NSButton }.first)
        #expect(name.frame.maxX < free.frame.minX && free.frame.maxX < button.frame.minX)
        #expect(free.frame.width >= free.intrinsicContentSize.width)
        #expect(cell.accessibilityHelp() == String(localized: "\(Format.bytes(123_000_000_000)) free"))
        let capacityTrailingEdge = free.frame.maxX
        cell.configure(title: "Macintosh HD", symbol: "internaldrive")
        cell.showFreeSpace(VolumeSpace(free: 900_000_000))
        cell.layoutSubtreeIfNeeded()
        #expect(button.isHidden && !free.isHidden)
        #expect(free.frame.maxX == capacityTrailingEdge)
        #expect(name.frame.maxX < free.frame.minX)
        cell.configure(title: "Favorite", symbol: "folder", help: "Folder help")
        cell.layoutSubtreeIfNeeded()
        #expect(free.isHidden && free.stringValue.isEmpty && button.isHidden)
        #expect(name.frame.maxX > capacityTrailingEdge)
        #expect(cell.toolTip == "Folder help" && cell.accessibilityHelp() == "Folder help")
    }

    @Test func scopedChangesAndFailedSamplesOnlyRefreshTheAffectedVisibleVolume() async throws {
        let local = URL(filePath: "/", directoryHint: .isDirectory)
        let share = URL(filePath: "/Volumes/NAS", directoryHint: .isDirectory)
        let clock = TestClock(), samples = Samples(), workspace = NotificationCenter()
        let cache = VolumeCapacityCache(reader: samples.reader, workspace: workspace, now: clock.now,
            mounts: { [volume(local.path), volume(share.path, local: false)] })
        let environment = try IndependentEnvironment(volumeSpace: cache, workspaceNotifications: workspace)
        let rows = SidebarDiskSpace(cache: cache) { _ in }
        rows.display([local, share])
        let localDisk = try #require(cache.disk(for: local)), remoteDisk = try #require(cache.disk(for: share))
        await localDisk.task?.value
        await remoteDisk.task?.value
        #expect(samples.requests.count == 2)
        clock.advance(by: 60)
        samples.free = nil
        let services = environment.services
        func send(_ changes: IndexChanges) {
            NotificationCenter.default.post(name: .indexDidChange, object: services.index, userInfo: [FileIndex.changesKey: changes])
        }
        var changes = IndexChanges()
        changes.insert("/Volumes/NAS/project", affectsCapacity: false)
        send(changes)
        #expect(remoteDisk.task == nil && localDisk.task == nil)
        send(.all)
        await localDisk.task?.value
        #expect(samples.requests.last == local && remoteDisk.task == nil)
        #expect(rows.value(for: local) == nil && rows.value(for: share)?.free == 100)
        for _ in 0..<50 { send(.all) }
        #expect(localDisk.task == nil && samples.requests.count == 3)
        clock.advance(by: 60)
        changes.insert("/Volumes/NAS/project/file")
        send(changes)
        await remoteDisk.task?.value
        #expect(samples.requests.last == share && localDisk.task == nil)
        let history = services.transfers.history
        history.clear()
        #expect(localDisk.task == nil)
        history.recordCreate("Copy", [local.appending(path: "local")], fileIdentities: [:])
        await localDisk.task?.value
        #expect(samples.requests.count == 5 && Array(samples.requests.suffix(3)) == [local, share, local])
        clock.advance(by: 60)
        services.files.deletionFinished(at: [share.appending(path: "removed")])
        await remoteDisk.task?.value
        #expect(samples.requests.count == 6 && samples.requests.last == share && localDisk.task == nil)
        withExtendedLifetime((environment, rows)) {}
    }

    @Test(.timeLimit(.minutes(1))) func completedOperationsGetOneFollowUpAndHidingTheLastRowCancelsIt() async throws {
        let root = URL(filePath: "/", directoryHint: .isDirectory), clock = TestClock()
        let (reads, continueRead) = AsyncStream<CheckedContinuation<VolumeSpace?, Never>>.makeStream()
        let (waits, continueDelay) = AsyncStream<CheckedContinuation<Void, Never>>.makeStream()
        var samples = reads.makeAsyncIterator(), delays = waits.makeAsyncIterator()
        let cache = VolumeCapacityCache(reader: VolumeSpaceReader(capacity: { _ in
            await withCheckedContinuation { continueRead.yield($0) }
        }), workspace: NotificationCenter(), now: clock.now, delay: { _ in
            await withCheckedContinuation { continueDelay.yield($0) }
        }, mounts: { [volume(root.path)] })
        let rows = SidebarDiskSpace(cache: cache) { _ in }
        rows.display([root])
        let disk = try #require(cache.disk(for: root))
        let first = try #require(await samples.next())
        cache.refreshObserved(changedPaths: ["/project"], after: .completedOperation)
        first.resume(returning: VolumeSpace(free: 100))
        await disk.task?.value
        let followUp = try #require(disk.deferredRefresh)
        let deadline = try #require(await delays.next())
        for _ in 0..<100 { cache.refreshObserved(changedPaths: ["/project"], after: .completedOperation) }
        #expect(disk.deferredRefresh == followUp && disk.task == nil)
        clock.advance(by: 60)
        deadline.resume()
        await followUp.value
        let second = try #require(await samples.next())
        second.resume(returning: VolumeSpace(free: 200))
        await disk.task?.value
        #expect(rows.value(for: root)?.free == 200 && disk.deferredRefresh == nil)
        cache.refreshObserved(changedPaths: ["/project"], after: .completedOperation)
        let pending = try #require(disk.deferredRefresh)
        let obsolete = try #require(await delays.next())
        rows.display([])
        #expect(pending.isCancelled && disk.deferredRefresh == nil)
        obsolete.resume()
        await pending.value
        #expect(disk.task == nil)
        continueDelay.finish()
        continueRead.finish()
    }

    @Test(.timeLimit(.minutes(1))) func aRemountedDiskRejectsAnOldReadAtTheSamePath() async throws {
        let workspace = NotificationCenter(), root = URL(filePath: "/Volumes/Share", directoryHint: .isDirectory)
        var mounted = [volume(root.path, local: false)]
        let (reads, continuations) = AsyncStream<CheckedContinuation<VolumeSpace?, Never>>.makeStream()
        var replies = reads.makeAsyncIterator()
        let cache = VolumeCapacityCache(reader: VolumeSpaceReader(capacity: { _ in
            await withCheckedContinuation { continuations.yield($0) }
        }), workspace: workspace, mounts: { mounted })
        let rows = SidebarDiskSpace(cache: cache) { _ in }
        rows.display([root])
        let previousMount = try #require(cache.disk(for: root))
        let old = try #require(previousMount.task)
        let first = try #require(await replies.next())
        let footer = BrowserVolumeSpace(cache: cache)
        footer.show(root)
        footer.requestDetails {}
        let tooltip = try #require(footer.detailsTask)
        await Task.yield()
        footer.cancelReads()
        await tooltip.value
        #expect(!old.isCancelled)
        for _ in 0..<100 {
            rows.display([])
            rows.display([root], refresh: true)
        }
        #expect(cache.disk(for: root)?.task == old)
        mounted = []
        workspace.post(name: NSWorkspace.didUnmountNotification, object: nil)
        #expect(old.isCancelled && previousMount.task == nil)
        rows.display([root])
        #expect(old.isCancelled && rows.value(for: root) == nil && cache.disk(for: root) == nil)
        mounted = [volume(root.path, device: 2, local: false)]
        workspace.post(name: NSWorkspace.didMountNotification, object: nil)
        rows.display([root])
        let work = try #require(cache.disk(for: root)?.task)
        let current = try #require(await replies.next())
        current.resume(returning: VolumeSpace(free: 200))
        await work.value
        first.resume(returning: VolumeSpace(free: 100))
        await old.value
        #expect(previousMount.value == nil && rows.value(for: root)?.free == 200)
        continuations.finish()
    }
}
