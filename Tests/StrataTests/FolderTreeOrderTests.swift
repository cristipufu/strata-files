import AppKit
import Testing
@testable import Strata
@testable import StrataAI
@testable import StrataConnections
@testable import StrataDev
@testable import StrataFiles
@testable import StrataQueue
@testable import StrataModel
@testable import StrataSearch

@MainActor struct FolderTreeOrderTests {
    private func makeTree(_ services: BrowserServices) -> FolderTreeController {
        FolderTreeController(places: services.places, home: services.homeFolder, workspace: services.workspaceNotifications,
                             transfers: services.transfers, preferences: services.preferences, remote: services.remote,
                             copies: services.copies, containerStore: services.containerStore, clipboard: services.clipboard,
                             watchBudget: FolderWatchers.Budget(limit: 4))
    }

    @Test func copyPathUsesTheSelectedFoldersPublicLocationOrLeavesTheClipboardAlone() throws {
        _ = NSApplication.shared
        let files = try TestTree("Project/Trip.zip", "other.txt")
        let env = try IndependentEnvironment()
        let tree = makeTree(env.services)
        let clipboard = env.services.clipboard
        let archive = files.url("Project/Trip.zip")
        let cache = try ArchiveCacheCopies.copy(of: archive, linkingTo: files.url("other.txt"))
        defer { ArchiveCache.remove(cache) }
        func copy(_ url: URL) throws {
            let menu = NSMenu()
            tree.addItems(for: FolderNode(url: url, title: url.lastPathComponent), to: menu)
            let item = try #require(menu.items.first { $0.title == StrataCommand.copyPath.title })
            menu.performActionForItem(at: menu.index(of: item))
        }
        try copy(files.url("Project"))
        #expect(clipboard.pasteboard.string(forType: .string) == files.url("Project").path)
        try copy(cache.appending(path: "contents", directoryHint: .isDirectory))
        #expect(clipboard.pasteboard.string(forType: .string) == archive.lexicallyStandardized.path)
        let revision = clipboard.pasteboard.changeCount
        try copy(cache)
        #expect(clipboard.pasteboard.changeCount == revision)
        #expect(files.snapshot() == ["Project/", "Project/Trip.zip", "other.txt"])
    }

    @Test func aMountedHomeAndRepeatedVolumesKeepOneNativeRowPerFolder() async throws {
        let files = try TestTree("Home/Child/", "Backup/")
        let before = files.snapshot()
        let home = files.url("Home").lexicallyStandardized
        let backup = files.url("Backup").lexicallyStandardized
        let disk = Place(title: "Backup", url: backup, symbol: "externaldrive", isEjectable: true)
        let volumes = [Place(title: "Mounted Home", url: home, symbol: "network", isEjectable: true), disk, disk]
        var mounted = volumes
        let environment = try IndependentEnvironment(readPlaces: { _ in .init(volumes: mounted) }, homeFolder: home)
        let services = environment.services
        services.places.refresh()
        await services.places.task?.value
        let tree = makeTree(services)
        tree.onEject = { _ in Issue.record("Refreshing the tree should not eject a disk") }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 260, height: 600),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = tree.view
        tree.isActive = true
        defer { tree.isActive = false; window.close() }
        let outline = try #require(tree.focusView as? NSOutlineView)
        func ejectButton(for item: FolderNode) throws -> NSButton {
            tree.view.layoutSubtreeIfNeeded()
            let row = outline.row(forItem: item)
            try #require(row >= 0)
            let cell = try #require(outline.view(atColumn: 0, row: row, makeIfNecessary: true) as? SidebarCellView)
            return try #require(cell.subviews.compactMap { $0 as? NSButton }.first)
        }
        let original = try #require(outline.item(atRow: 0) as? FolderNode)
        tree.reveal(home)

        // Check the next refresh before AppKit can receive the same outline item at two indexes.
        let roots = tree.currentRoots()
        try #require(Set(roots.map(ObjectIdentifier.init)).count == roots.count)
        #expect(roots.filter { $0.kind == .folder }.map(\.url) == [home, backup])
        #expect(original.symbol == "house")
        #expect(!original.isEjectable)
        let backupRow = try #require(roots.first { $0.url == backup })
        try #require(backupRow.isEjectable)
        try #require(try !ejectButton(for: backupRow).isHidden)

        tree.cloudFolders = [CloudFolder(url: backup, title: "Cloud Backup")]
        #expect(outline.numberOfChildren(ofItem: nil) == roots.count)
        for disks in [[], volumes] {
            mounted = disks
            services.places.refresh()
            await services.places.task?.value
            #expect(outline.numberOfChildren(ofItem: nil) == roots.count)
            #expect(outline.item(atRow: outline.selectedRow) as? FolderNode === original)
            #expect(backupRow.isEjectable == !disks.isEmpty)
            #expect(backupRow.title == (disks.isEmpty ? "Cloud Backup" : "Backup"))
            #expect(backupRow.symbol == (disks.isEmpty ? "icloud" : "externaldrive"))
            #expect(try ejectButton(for: backupRow).isHidden == disks.isEmpty)
        }
        #expect(files.snapshot() == before)
        withExtendedLifetime(environment) {}
    }

    @Test func repeatedSavedServersKeepOneRowPerIDAndUseTheFirstDefinition() throws {
        let environment = try IndependentEnvironment()
        let first = RemoteServer(id: UUID().uuidString, kind: .sftp, name: "Work", host: "alpha", user: "me")
        let second = RemoteServer(id: UUID().uuidString, kind: .sftp, name: "Work", host: "beta", user: "me")
        let duplicate = RemoteServer(id: first.id, kind: .sftp, name: "Old name", host: "alpha", user: "me")
        let saved = try JSONEncoder().encode([first, second, duplicate])
        environment.defaults.set(saved, forKey: "remoteServers")
        let servers = makeTree(environment.services).currentRoots().filter { $0.kind == .server }
        #expect(servers.map { $0.url.lastPathComponent } == [first.id, second.id])
        #expect(servers.map(\.title) == [first.name, second.name])
        #expect(environment.defaults.data(forKey: "remoteServers") == saved)
    }

    @Test(arguments: [false, true])
    func aRemovedCloudFolderDropsItsReadEvenWhenReplacedAtTheSamePath(_ replaced: Bool) async throws {
        let files = try TestTree("Home/Child/", "Cloud/Child/")
        let before = files.snapshot()
        let environment = try IndependentEnvironment(homeFolder: files.url("Home").lexicallyStandardized)
        let tree = makeTree(environment.services)
        tree.loadViewIfNeeded()
        let cloud = CloudFolder(url: files.url("Cloud").lexicallyStandardized, title: "Cloud")
        tree.cloudFolders = [cloud]
        tree.isActive = true
        defer { tree.isActive = false; withExtendedLifetime(environment) {} }
        let outline = try #require(tree.focusView as? NSOutlineView)
        let old = try #require(tree.currentRoots().first { $0.url == cloud.url })
        tree.reveal(files.url("Cloud/Child"))
        try #require(old.isLoading)
        tree.cloudFolders = []
        if replaced { tree.cloudFolders = [cloud] }
        try #require(outline.row(forItem: old) < 0)

        let replacement = tree.currentRoots().first { $0.url == cloud.url }
        let deadline = ContinuousClock.now + .seconds(15)
        while old.isLoading || replacement?.isLoading == true {
            try #require(ContinuousClock.now < deadline)
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(old.children == nil)
        #expect(old.waiters.isEmpty)
        if replaced {
            let newRoot = try #require(replacement)
            #expect(newRoot !== old)
            #expect(outline.isItemExpanded(newRoot))
            let child = try #require(newRoot.children?.first)
            #expect(outline.item(atRow: outline.selectedRow) as? FolderNode === child)
        }
        #expect(files.snapshot() == before)
    }

    @Test func similarlySpelledLocationsHaveIndependentRowsAndSelections() throws {
        let files = try TestTree("Home/", "untouched")
        let environment = try IndependentEnvironment(homeFolder: files.url("Home").lexicallyStandardized)
        let tree = makeTree(environment.services)
        tree.loadViewIfNeeded()
        let first = CloudFolder(url: files.url("\u{212B}").lexicallyStandardized, title: "First")
        let second = CloudFolder(url: files.url("\u{00C5}").lexicallyStandardized, title: "Second")
        try #require(first.url != second.url && first.url.path == second.url.path)
        tree.cloudFolders = [first, second]
        tree.isActive = true
        defer { tree.isActive = false; withExtendedLifetime(environment) {} }
        let outline = try #require(tree.focusView as? NSOutlineView)
        let a = try #require(tree.currentRoots().first { $0.url == first.url })
        let b = try #require(tree.currentRoots().first { $0.url == second.url })
        try #require(a !== b)
        tree.reveal(second.url)
        #expect(outline.item(atRow: outline.selectedRow) as? FolderNode === b)
        tree.cloudFolders = [second, first]
        #expect(outline.item(atRow: outline.selectedRow) as? FolderNode === b)
        tree.reveal(first.url)
        #expect(outline.item(atRow: outline.selectedRow) as? FolderNode === a)
        #expect(files.snapshot() == ["Home/", "untouched"])
    }

    @Test func trashStaysLastWhetherOrNotContainersAreAvailable() throws {
        let environment = try IndependentEnvironment()
        let tree = makeTree(environment.services)
        for containers in [false, true, false, true] {
            let roots = tree.currentRoots(hasContainers: containers)
            #expect(roots.first?.url == Places.home)
            let trash = try #require(roots.last)
            #expect(trash.kind == .trash)
            #expect(trash.url == Trash.home)
            #expect(roots.filter { $0.kind == .trash }.count == 1)
            #expect(roots.filter { $0.kind == .containers }.count == (containers ? 1 : 0))
            #expect(!roots.dropLast().contains { $0.kind == .trash })
        }
    }
}
