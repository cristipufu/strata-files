import AppKit
import Testing
@testable import Strata
@testable import StrataFiles
@testable import StrataModel

/// The disks in the sidebar show their free space, read only when someone can see it and something may have changed it.
@MainActor struct SidebarDiskSpaceTests {
    private actor Capacity {
        private(set) var calls: [String] = []
        private var free: [String: Int64]
        private var held: [CheckedContinuation<Void, Never>] = []
        private var holding = false

        init(_ free: [String: Int64]) { self.free = free }

        func read(_ url: URL) async -> VolumeSpace {
            calls.append(url.path)
            let value = free[url.path] ?? 0
            if holding { await withCheckedContinuation { held.append($0) } }
            return VolumeSpace(free: value, total: 1000)
        }

        func set(_ path: String, to value: Int64) { free[path] = value }
        func hold() { holding = true }
        func release() {
            holding = false
            let waiting = held
            held = []
            for read in waiting { read.resume() }
        }
    }

    private actor TrashSizes {
        private(set) var asked = 0
        private(set) var answered = 0
        private var current: Int64?
        private var held: [CheckedContinuation<Void, Never>] = []
        private var holdFirst: Bool

        init(_ current: Int64?, holdFirst: Bool = false) {
            self.current = current
            self.holdFirst = holdFirst
        }

        func set(_ size: Int64?) { current = size }

        func read() async -> Int64? {
            asked += 1
            let size = current
            if holdFirst, asked == 1 { await withCheckedContinuation { held.append($0) } }
            answered += 1
            return size
        }

        func release() {
            holdFirst = false
            for read in held { read.resume() }
            held = []
        }
    }

    private actor Ticks {
        private var waiting: [CheckedContinuation<Void, Error>] = []
        private(set) var asked = 0

        func wait() async throws {
            asked += 1
            try await withCheckedThrowingContinuation { waiting.append($0) }
        }

        func tick() {
            let now = waiting
            waiting = []
            for tick in now { tick.resume() }
        }
    }

    private static let internalDisk = Place(title: "Macintosh HD", url: URL(filePath: "/Volumes/Macintosh HD", directoryHint: .isDirectory), symbol: "internaldrive")
    private static let externalDisk = Place(title: "Backup", url: URL(filePath: "/Volumes/Backup", directoryHint: .isDirectory), symbol: "externaldrive", isEjectable: true)
    private static let share = Place(title: "Share", url: URL(filePath: "/Volumes/Share", directoryHint: .isDirectory), symbol: "network", isEjectable: true)

    private struct Setup {
        let environment: IndependentEnvironment
        let sidebar: SidebarViewController
        let window: SidebarTestWindow
    }

    private func setUp(_ disks: [Place], reads: Capacity, trash: TrashSizes? = nil) async throws -> Setup {
        let environment = try IndependentEnvironment(readPlaces: { _ in PlaceChecks.Snapshot(volumes: disks) },
                                                     volumeSpace: VolumeSpaceReader(capacity: { await reads.read($0) },
                                                                                    trashSize: { await trash?.read() }))
        environment.preferences.favoritePaths = []
        let places = environment.services.places
        places.refresh()
        await places.task?.value
        let sidebar = SidebarViewController(services: environment.services)
        let window = SidebarTestWindow(sidebar: sidebar)
        _ = sidebar.view
        return Setup(environment: environment, sidebar: sidebar, window: window)
    }

    private func item(_ title: String, in sidebar: SidebarViewController) throws -> SidebarItem {
        try #require(sidebar.sections.first { $0.id == "locations" }?.items.first { $0.title == title })
    }

    private func shownDetail(of item: SidebarItem, in sidebar: SidebarViewController) throws -> String? {
        let row = sidebar.outline.row(forItem: item)
        try #require(row >= 0)
        let cell = try #require(sidebar.outline.view(atColumn: 0, row: row, makeIfNecessary: true) as? SidebarCellView)
        return cell.detailText
    }

    @Test func eachDiskShowsItsFreeSpaceAndFollowsChanges() async throws {
        let reads = Capacity([Self.internalDisk.url.path: 300_000_000_000, Self.externalDisk.url.path: 5_000_000_000])
        let setup = try await setUp([Self.internalDisk, Self.externalDisk], reads: reads)
        defer { withExtendedLifetime(setup) {} }
        let sidebar = setup.sidebar
        sidebar.viewDidAppear()
        await sidebar.diskSpace.finishReads()
        let internalRow = try item("Macintosh HD", in: sidebar), externalRow = try item("Backup", in: sidebar)
        #expect(internalRow.detail == Format.bytes(300_000_000_000) && externalRow.detail == Format.bytes(5_000_000_000))
        #expect(try shownDetail(of: internalRow, in: sidebar) == Format.bytes(300_000_000_000))
        #expect(internalRow.help == String(localized: "\(Format.bytes(300_000_000_000)) free", comment: "Status bar: physically free space on the folder’s disk"))
        let trash = try #require(sidebar.sections.first { $0.id == "locations" }?.items.first { $0.url == Trash.home })
        #expect(trash.detail == nil)

        await reads.set(Self.internalDisk.url.path, to: 12_000_000_000)
        sidebar.diskSpace.refresh()
        await sidebar.diskSpace.finishReads()
        #expect(try shownDetail(of: try item("Macintosh HD", in: sidebar), in: sidebar) == Format.bytes(12_000_000_000))
        #expect(try shownDetail(of: try item("Backup", in: sidebar), in: sidebar) == Format.bytes(5_000_000_000))
    }

    @Test func aDisksFreeSpaceStaysClearOfItsEjectButtonAndTheNameGivesWay() async throws {
        let backup = Place(title: "A backup disk with a name far too long for the sidebar to show", url: Self.externalDisk.url,
                           symbol: "externaldrive", isEjectable: true)
        let reads = Capacity([backup.url.path: 5_000_000_000])
        let setup = try await setUp([backup], reads: reads)
        defer { withExtendedLifetime(setup) {} }
        let sidebar = setup.sidebar
        sidebar.viewDidAppear()
        await sidebar.diskSpace.finishReads()
        sidebar.outline.layoutSubtreeIfNeeded()
        let row = sidebar.outline.row(forItem: try item(backup.title, in: sidebar))
        let cell = try #require(sidebar.outline.view(atColumn: 0, row: row, makeIfNecessary: true) as? SidebarCellView)
        cell.layoutSubtreeIfNeeded()
        let labels = cell.subviews.compactMap { $0 as? NSTextField }
        let name = try #require(labels.first { $0.stringValue == backup.title })
        let space = try #require(labels.first { $0.stringValue == Format.bytes(5_000_000_000) })
        let button = try #require(cell.subviews.compactMap { $0 as? NSButton }.first)
        #expect(space.frame.width >= space.fittingSize.width)
        #expect(name.frame.maxX <= space.frame.minX)
        #expect(space.frame.maxX <= button.frame.minX)
        #expect(button.frame.maxX <= cell.bounds.maxX)
    }

    private func trashRow(_ sidebar: SidebarViewController) throws -> SidebarItem {
        try #require(sidebar.sections.flatMap(\.items).first { $0.url == Trash.home })
    }

    private func until(_ condition: () -> Bool) async throws {
        for _ in 0..<1000 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        try #require(condition())
    }

    @Test func aDiskSeenAmongTheFrequentFoldersShowsNoSizeBecauseItsShownWhereItBelongs() async throws {
        let reads = Capacity([Self.internalDisk.url.path: 300_000_000_000])
        let setup = try await setUp([Self.internalDisk], reads: reads)
        defer { withExtendedLifetime(setup) {} }
        let sidebar = setup.sidebar
        setup.environment.services.visits.record(Self.internalDisk.url)
        sidebar.reload()
        sidebar.viewDidAppear()
        await sidebar.diskSpace.finishReads()
        let frequent = try #require(sidebar.sections.first { $0.id == "frequent" }?.items.first { $0.url == Self.internalDisk.url.lexicallyStandardized })
        let place = try item("Macintosh HD", in: sidebar)
        #expect(frequent !== place)
        #expect(place.detail == Format.bytes(300_000_000_000))
        #expect(frequent.detail == nil && frequent.help == nil)
        #expect(try shownDetail(of: frequent, in: sidebar) == nil)
        await reads.set(Self.internalDisk.url.path, to: 5)
        sidebar.diskSpace.refresh()
        await sidebar.diskSpace.finishReads()
        #expect(try shownDetail(of: try item("Macintosh HD", in: sidebar), in: sidebar) == Format.bytes(5))
        #expect(try shownDetail(of: frequent, in: sidebar) == nil)
    }

    @Test func theTrashRowShowsWhatTheTrashHoldsAndFollowsItsChanges() async throws {
        let trash = TrashSizes(4_000_000_000)
        let setup = try await setUp([], reads: Capacity([:]), trash: trash)
        defer { withExtendedLifetime(setup) {} }
        let sidebar = setup.sidebar
        sidebar.viewDidAppear()
        try await until { (try? trashRow(sidebar))?.detail == Format.bytes(4_000_000_000) }
        #expect(try shownDetail(of: try trashRow(sidebar), in: sidebar) == Format.bytes(4_000_000_000))

        await trash.set(nil)
        NotificationCenter.default.post(name: .trashChanged, object: nil)
        try await until { (try? trashRow(sidebar))?.detail == nil }
        #expect(try shownDetail(of: try trashRow(sidebar), in: sidebar) == nil)
        await trash.set(7_000_000)
        NotificationCenter.default.post(name: .trashChanged, object: nil)
        try await until { (try? trashRow(sidebar))?.detail == Format.bytes(7_000_000) }
        // Rebuilding the sidebar keeps what was read.
        sidebar.reload()
        #expect(try trashRow(sidebar).detail == Format.bytes(7_000_000))
    }

    @Test func theTrashIsNotMeasuredWhileTheSidebarCannotBeSeen() async throws {
        let trash = TrashSizes(1)
        let setup = try await setUp([], reads: Capacity([:]), trash: trash)
        defer { withExtendedLifetime(setup) {} }
        setup.window.unobscured = false
        NotificationCenter.default.post(name: .trashChanged, object: nil)
        setup.sidebar.viewDidAppear()
        for _ in 0..<20 { await Task.yield() }
        #expect(await trash.asked == 0)
        #expect(try trashRow(setup.sidebar).detail == nil)
    }

    @Test func aMeasurementThatFinishesLateNeverReplacesANewerOne() async throws {
        let trash = TrashSizes(111, holdFirst: true)
        let setup = try await setUp([], reads: Capacity([:]), trash: trash)
        defer { withExtendedLifetime(setup) {} }
        let sidebar = setup.sidebar
        sidebar.viewDidAppear()
        while await trash.asked < 1 { await Task.yield() }
        await trash.set(222)
        NotificationCenter.default.post(name: .trashChanged, object: nil)
        try await until { (try? trashRow(sidebar))?.detail == Format.bytes(222) }
        await trash.release()
        while await trash.answered < 2 { await Task.yield() }
        for _ in 0..<200 { await Task.yield() }
        #expect(try trashRow(sidebar).detail == Format.bytes(222))
    }

    @Test func nothingIsReadWhileTheSidebarCannotBeSeen() async throws {
        let reads = Capacity([Self.internalDisk.url.path: 1])
        let setup = try await setUp([Self.internalDisk], reads: reads)
        defer { withExtendedLifetime(setup) {} }
        setup.window.unobscured = false
        setup.sidebar.diskSpace.refresh()
        NotificationCenter.default.post(name: .trashChanged, object: nil)
        await setup.sidebar.diskSpace.finishReads()
        #expect(await reads.calls.isEmpty)

        setup.window.unobscured = true
        setup.sidebar.diskSpace.refresh()
        await setup.sidebar.diskSpace.finishReads()
        let calls = await reads.calls
        #expect(!calls.isEmpty && calls.allSatisfy { $0 == Self.internalDisk.url.path })
    }

    @Test func aChangeDuringAReadIsReadOnceMoreAndNeverMissed() async throws {
        let reads = Capacity([Self.internalDisk.url.path: 100])
        let setup = try await setUp([Self.internalDisk], reads: reads)
        defer { withExtendedLifetime(setup) {} }
        let space = setup.sidebar.diskSpace
        await reads.hold()
        space.refresh()
        await reads.set(Self.internalDisk.url.path, to: 200)
        space.refresh()
        space.refresh()
        await reads.release()
        await space.finishReads()
        #expect(await reads.calls.count >= 2)
        #expect(space.space(of: Self.internalDisk.url)?.free == 200)
    }

    @Test func everyThirtySecondsWhileStrataIsInFrontDisksAreReadButSharesAreNot() async throws {
        let reads = Capacity([Self.internalDisk.url.path: 100, Self.share.url.path: 100])
        let ticks = Ticks()
        let environment = try IndependentEnvironment(readPlaces: { _ in PlaceChecks.Snapshot(volumes: [Self.internalDisk, Self.share]) })
        let space = SidebarDiskSpace(reader: VolumeSpaceReader(capacity: { await reads.read($0) }), pause: { _ in try await ticks.wait() },
                                     isShown: { true })
        defer { withExtendedLifetime(environment) {} }
        space.follow([Self.internalDisk, Self.share])
        await space.finishReads()
        #expect(await reads.calls.sorted() == [Self.internalDisk.url.path, Self.share.url.path])

        space.startTicking()
        space.startTicking()
        while await ticks.asked == 0 { await Task.yield() }
        #expect(await ticks.asked == 1)
        await reads.set(Self.internalDisk.url.path, to: 50)
        await ticks.tick()
        while space.space(of: Self.internalDisk.url)?.free != 50 { await Task.yield() }
        #expect(await reads.calls.filter { $0 == Self.share.url.path }.count == 1)
        #expect(await reads.calls.filter { $0 == Self.internalDisk.url.path }.count == 2)

        space.stopTicking()
        #expect(space.ticking == nil)
        await ticks.tick()
        await Task.yield()
        #expect(await reads.calls.count == 3)
    }

    @Test func aDiskThatLeavesIsForgottenAndAReadFinishingLateChangesNothing() async throws {
        let reads = Capacity([Self.internalDisk.url.path: 100, Self.externalDisk.url.path: 7])
        let space = SidebarDiskSpace(reader: VolumeSpaceReader(capacity: { await reads.read($0) }), isShown: { true })
        var changes = 0
        space.changed = { changes += 1 }
        await reads.hold()
        space.follow([Self.internalDisk, Self.externalDisk])
        space.follow([Self.internalDisk])
        await reads.release()
        await space.finishReads()
        #expect(space.space(of: Self.externalDisk.url) == nil)
        #expect(space.space(of: Self.internalDisk.url)?.free == 100)
        #expect(changes == 1)

        space.follow([])
        #expect(space.space(of: Self.internalDisk.url) == nil)
    }

    @Test func aDiskTheReaderCannotAnswerShowsNoSpace() async throws {
        let space = SidebarDiskSpace(reader: VolumeSpaceReader(capacity: { _ in nil }), isShown: { true })
        space.follow([Self.internalDisk])
        await space.finishReads()
        #expect(space.space(of: Self.internalDisk.url) == nil)
    }
}
