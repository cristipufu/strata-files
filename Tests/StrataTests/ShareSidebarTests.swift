import AppKit
import os
import Testing
@testable import Strata
@testable import StrataFiles
@testable import StrataModel
@testable import StrataQueue

@MainActor struct ShareSidebarTests {
    private final class Fixture {
        let files: TestTree
        let disks = OSAllocatedUnfairLock(initialState: [Place]())
        let ejected = OSAllocatedUnfairLock(initialState: [URL]())
        let environment: IndependentEnvironment
        let sidebar: SidebarViewController
        let tree: FolderTreeController
        let share: SavedShare
        var services: BrowserServices { environment.services }
        var folder: URL { files.url("mount").lexicallyStandardized }
        var allItems: [SidebarItem] { sidebar.sections.flatMap(\.items) }

        init() throws {
            _ = NSApplication.shared
            files = try TestTree("home/", "mount/", "keep.txt")
            environment = try IndependentEnvironment(readPlaces: { [disks] _ in .init(volumes: disks.withLock { $0 }) },
                unmount: { [ejected] url in ejected.withLock { $0.append(url) } }, homeFolder: files.url("home"))
            environment.preferences.favoritePaths = []
            sidebar = SidebarViewController(services: environment.services)
            sidebar.view.frame = NSRect(x: 0, y: 0, width: 250, height: 800)
            tree = try #require(sidebar.children.compactMap { $0 as? FolderTreeController }.first)
            let address = try #require(ShareAddress(ServerConnection.url(from: "nfs://nas.example.invalid/export").get()))
            share = try environment.services.remote.shares.prepare(address, name: "Projects", editing: nil).finish()
        }

        func show(_ volumes: [Place]) async {
            disks.withLock { $0 = volumes }
            services.places.refresh()
            while let read = services.places.task { await read.value }
        }

        func volume(_ address: URL?) -> Place {
            Place(title: "Mounted", url: folder, symbol: "network", isEjectable: true, remountAddress: address)
        }

        func row() throws -> SidebarItem {
            let rows = sidebar.sections.first { $0.id == "servers" }?.items.filter { $0.target == .share(share) } ?? []
            #expect(rows.count == 1)
            return try #require(rows.first)
        }

        func root() throws -> FolderNode {
            let rows = tree.currentRoots(hasContainers: false).filter { $0.share == share }
            #expect(rows.count == 1)
            return try #require(rows.first)
        }
    }

    @Test func aSingleRowKeepsMountedActionsInBothModesAndEjectingKeepsTheProfile() async throws {
        let f = try Fixture()
        let address = f.share.address.url
        let offline = try f.row()
        #expect(offline.url == nil && offline.tint == nil && !offline.isEjectable)
        #expect(try f.root().kind == .share)
        await f.show([f.volume(address)])
        let mounted = try f.row()
        #expect(mounted.diskURL == f.folder && mounted.tint == .systemGreen && mounted.isEjectable)
        #expect(f.allItems.filter { $0.url == f.folder }.count == 1)
        let root = try f.root()
        #expect(root.kind == .folder && root.url == f.folder && root.isEjectable && root.title == f.share.name)
        #expect(f.tree.currentRoots(hasContainers: false).filter { $0.url == f.folder }.count == 1)
        f.sidebar.highlight(.folder(f.folder))
        #expect(f.sidebar.outline.item(atRow: f.sidebar.outline.selectedRow) as? SidebarItem === mounted)
        f.environment.preferences.sidebarSeparatesDevices = true
        #expect(f.allItems.filter { $0.url == f.folder }.count == 1)
        f.environment.preferences.hiddenSidebarSections = ["servers"]
        #expect(f.sidebar.sections.first { $0.id == "devices" }?.items.map(\.url) == [f.folder])
        f.environment.preferences.hiddenSidebarSections = []
        let eject = try #require(f.services.volumeEjector.eject(f.folder, from: nil))
        await eject.value
        await f.show([])
        #expect(f.ejected.withLock { $0 } == [f.folder])
        #expect(f.services.remote.shares.all == [f.share])
        #expect(try f.row().url == nil && f.root().kind == .share)
        await f.show([f.volume(address)])
        #expect(f.services.remote.shares.forget(f.share))
        #expect(f.allItems.filter { $0.url == f.folder }.map(\.title) == ["Mounted"])
        #expect(f.tree.currentRoots(hasContainers: false).first { $0.url == f.folder }?.share == nil)
        #expect(f.ejected.withLock { $0 } == [f.folder])
    }

    @Test func anUnrecognizedOrReplacedVolumeNeverInheritsTheSavedAddress() async throws {
        let f = try Fixture()
        for address in [URL(string: "nfs://nas.example.invalid/EXPORT"), URL(string: "nfs://other/export"), nil] {
            await f.show([f.volume(address)])
            let row = try f.row()
            #expect(row.url == nil && row.diskURL == nil && row.tint == nil && !row.isEjectable)
            #expect(f.allItems.filter { $0.url == f.folder }.map(\.title) == ["Mounted"])
            #expect(try f.root().kind == .share)
        }
    }

    @Test func liveFolderTreeChangesBetweenOfflineAndMountedWithoutNavigating() async throws {
        let f = try Fixture()
        f.environment.preferences.sidebarShowsTree = true
        let outline = try #require(f.tree.focusView as? NSOutlineView)
        var navigations: [SidebarTarget] = []
        f.sidebar.onSelect = { navigations.append($0) }
        func shareRow() throws -> FolderNode {
            let nodes = (0..<outline.numberOfRows).compactMap { outline.item(atRow: $0) as? FolderNode }
            let shares = nodes.filter { $0.share?.id == f.share.id }
            try #require(shares.count == 1)
            return try #require(shares.first)
        }
        let offline = try shareRow()
        #expect(offline.kind == .share && !outline.isExpandable(offline))
        await f.show([f.volume(f.share.address.url)])
        let mounted = try shareRow()
        #expect(mounted.kind == .folder && mounted.url == f.folder)
        f.sidebar.highlight(.folder(f.folder))
        #expect(outline.item(atRow: outline.selectedRow) as? FolderNode === mounted)
        try f.services.remote.shares.prepare(f.share.address, name: "Updated", editing: f.share).finish()
        #expect(try shareRow().title == "Updated")
        await f.show([])
        let again = try shareRow()
        #expect(again.kind == .share && again.folder == nil && !again.isEjectable)
        #expect(navigations.isEmpty)
    }

    @Test func ambiguousVolumesNeverSupplyASavedRowsFileTarget() throws {
        let f = try Fixture()
        let first = f.volume(f.share.address.url)
        let second = Place(title: "Second", url: f.files.url("home"), symbol: "network", isEjectable: true,
                           remountAddress: f.share.address.url)
        for volumes in [[first, second], [second, first], [first, f.volume(nil)]] {
            let snapshot = PlaceChecks.Snapshot(volumes: volumes)
            let locations = ShareLocations(shares: [f.share], snapshot: snapshot)
            #expect(snapshot.mountedVolume(for: f.share.address) == nil)
            #expect(locations.volume(for: f.share) == nil)
            #expect(locations.share(on: first) == nil)
        }
    }

    @Test func aShareMenuUsesItsOwnAddressAndIgnoresAReplacedProfile() throws {
        let f = try Fixture()
        let place = NSMenu(), tree = NSMenu()
        f.sidebar.updateMenu(place, for: try f.row())
        f.tree.addItems(for: try f.root(), to: tree)
        for menu in [place, tree] {
            let actions = menu.items.compactMap(\.action)
            for name in ["editServer:", "copyServerAddress:", "removeServer:"] {
                #expect(actions.contains(NSSelectorFromString(name)))
            }
            #expect(!actions.contains(NSSelectorFromString("disconnectServer:")))
            let copy = try #require(menu.items.first { $0.action == NSSelectorFromString("copyServerAddress:") })
            menu.performActionForItem(at: menu.index(of: copy))
            #expect(f.services.clipboard.pasteboard.string(forType: .string) == f.share.address.string)
        }
        let updated = try f.services.remote.shares.prepare(f.share.address, name: "Updated", editing: f.share).finish()
        f.services.clipboard.copyText("kept")
        let stale = try #require(place.items.first { $0.action == NSSelectorFromString("copyServerAddress:") })
        place.performActionForItem(at: place.index(of: stale))
        #expect(f.services.clipboard.pasteboard.string(forType: .string) == "kept")
        #expect(f.services.remote.shares.all == [updated])
    }

    @Test func offlineAndReplacedMountsRefuseFileDropsAndEjectActions() async throws {
        let f = try Fixture()
        let drag = FileDrag([f.files.url("keep.txt")], offering: .copy)
        defer { drag.draggingPasteboard.releaseGlobally() }
        let outline = NSOutlineView()
        func refuses(_ row: SidebarItem, _ node: FolderNode) {
            let at = NSOutlineViewDropOnItemIndex
            #expect(f.sidebar.outlineView(outline, validateDrop: drag, proposedItem: row, proposedChildIndex: at).isEmpty)
            #expect(f.tree.outlineView(outline, validateDrop: drag, proposedItem: node, proposedChildIndex: at).isEmpty)
            #expect(!f.sidebar.outlineView(outline, acceptDrop: drag, item: row, childIndex: at))
            #expect(!f.tree.outlineView(outline, acceptDrop: drag, item: node, childIndex: at))
            f.sidebar.fileDrops.cancel()
            f.tree.fileDrops.cancel()
        }
        try refuses(f.row(), f.root())
        await f.show([f.volume(f.share.address.url)])
        let row = try f.row(), node = try f.root()
        let child = FolderNode(url: f.folder.appending(path: "child"), title: "child", parent: node.folder)
        let menu = NSMenu(), treeMenu = NSMenu()
        f.sidebar.updateMenu(menu, for: row)
        f.tree.addItems(for: node, to: treeMenu)
        let eject = try #require(menu.items.first { $0.action == NSSelectorFromString("ejectItem:") })
        let ejectTree = try #require(treeMenu.items.first { $0.action == NSSelectorFromString("ejectNode:") })
        f.environment.preferences.hiddenSidebarSections = ["servers"]
        let disk = try #require(f.allItems.first { $0.url == f.folder })
        await f.show([f.volume(URL(string: "nfs://other.example.invalid/export"))])
        refuses(row, node)
        refuses(disk, node)
        #expect(!f.tree.outlineView(outline, acceptDrop: drag, item: child, childIndex: NSOutlineViewDropOnItemIndex))
        f.tree.fileDrops.cancel()
        #expect(!f.sidebar.validateMenuItem(eject))
        #expect(!f.tree.validateMenuItem(ejectTree))
        menu.performActionForItem(at: menu.index(of: eject))
        treeMenu.performActionForItem(at: treeMenu.index(of: ejectTree))
        for task in f.services.volumeEjector.tasks.values { await task.value }
        #expect(f.ejected.withLock { $0.isEmpty })
        #expect(f.services.transfers.jobs.isEmpty)
        #expect(f.files.snapshot() == ["home/", "keep.txt", "mount/"])
    }

    @Test func forgettingAShareWhileADropIsPendingDoesNotStartATransfer() async throws {
        let f = try Fixture()
        await f.show([f.volume(f.share.address.url)])
        let row = try f.row(), node = try f.root()
        let drag = FileDrag([f.files.url("keep.txt")], offering: .copy)
        defer { drag.draggingPasteboard.releaseGlobally() }
        let outline = NSOutlineView(), at = NSOutlineViewDropOnItemIndex
        try #require(f.sidebar.outlineView(outline, acceptDrop: drag, item: row, childIndex: at))
        try #require(f.tree.outlineView(outline, acceptDrop: drag, item: node, childIndex: at))
        try #require(f.services.remote.shares.forget(f.share))
        await f.sidebar.fileDrops.settled()
        await f.tree.fileDrops.settled()
        #expect(f.services.transfers.jobs.isEmpty)
        #expect(f.files.snapshot() == ["home/", "keep.txt", "mount/"])
    }

    @Test func promisedFilesRespectCancellationAndTheMountThatAcceptedThem() async throws {
        let f = try Fixture()
        await f.show([f.volume(f.share.address.url)])
        let folder = try #require(f.row().folder)
        let queue = f.services.transfers
        var received: (@MainActor ([URL]) -> Void)?
        let drops = SidebarFileDrops(transfers: queue, places: f.services.places, shares: f.services.remote.shares) {
            _, target, _, then in
            #expect(target == f.folder)
            received = then
            return true
        }
        let drag = FileDrag(promising: ["keep.txt": "promised"])
        defer { drag.draggingPasteboard.releaseGlobally() }
        let staged = [f.files.url("keep.txt")]
        func accept() throws -> @MainActor ([URL]) -> Void {
            received = nil
            try #require(drops.accept([], into: folder, info: drag, in: f.sidebar.view))
            return try #require(received)
        }
        let cancelled = try accept()
        drops.cancel()
        let replaced = try accept()
        cancelled(staged)
        #expect(queue.jobs.isEmpty)
        await f.show([f.volume(URL(string: "nfs://another.invalid/export"))])
        replaced(staged)
        #expect(queue.jobs.isEmpty)
        #expect(f.files.snapshot() == ["home/", "keep.txt", "mount/"])
        await f.show([f.volume(f.share.address.url)])
        try accept()(staged)
        let job = try #require(queue.jobs.first as? TransferJob)
        await job.finished()
        #expect(queue.jobs.count == 1 && job.mode == .copy && job.state == .finished)
        #expect(f.files.snapshot() == ["home/", "keep.txt", "mount/", "mount/keep.txt"])
    }
}
