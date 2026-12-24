import CoreServices
import CryptoKit
import Foundation
import Testing
import os
@testable import Strata
@testable import StrataIndex
@testable import StrataModel

/// Cloud accounts and iCloud Drive lie in the Library folder, which search leaves out by default.
struct CloudFolderSearchTests {
    private static let accounts = "home/Library/CloudStorage", iCloud = "home/Library/Mobile Documents/com~apple~CloudDocs"
    private static let account = accounts + "/OneDrive-Personal"

    /// An index worker launched over the home folder of a tree, on events the test sends.
    private struct Launch {
        let worker: IndexWorker
        let store: IndexStore
        let phases = IndexPhaseLog()
        let changes = OSAllocatedUnfairLock(initialState: [IndexChanges]())
        let reads = OSAllocatedUnfairLock(initialState: [String]())
        private let nextEventID = OSAllocatedUnfairLock(initialState: FSEventsStream.currentEventID + 1)

        @MainActor init(_ config: IndexConfig, onlyInTheCloud: Set<String> = []) async throws {
            let read: IndexWorker.DirectoryRead = { [reads] path, items, names, buffer, stop in
                reads.withLock { $0.append(path) }
                guard !onlyInTheCloud.contains(path) else { return EDEADLK }
                return BulkDirectoryReader.readIndexedDirectory(path, items: &items, names: &names, buffer: buffer, shouldStop: stop)
            }
            let worker = IndexWorker(watchesChanges: false, saveInterval: .infinity, fastFlushInterval: 3600,
                                     readDirectory: read, readScannedDirectory: read)
            let stores = OSAllocatedUnfairLock(initialState: [IndexStore]())
            worker.onStore = { store in stores.withLock { $0.append(store) } }
            worker.onPhase = { [phases] in phases.record($0) }
            worker.onChange = { [changes] change in changes.withLock { $0.append(change) } }
            await withCheckedContinuation { done in worker.start(config) { done.resume() } }
            self.worker = worker
            store = try #require(stores.withLock { $0.last })
        }

        /// Returns once the folders at `paths` were read again and the index saved.
        func refresh(_ paths: [String]) async {
            let id = nextEventID.withLock { id in id += 1; return id }
            worker.receive(paths.map { .change($0, id: id) })
            await save()
        }

        func save() async {
            await withCheckedContinuation { done in worker.saveWhenIdle { done.resume() } }
        }

        func update(_ config: IndexConfig) async {
            await withCheckedContinuation { done in worker.update(config) { done.resume() } }
        }
    }

    /// What the app configures for a home folder in `tree`. Whether the tests run with Full Disk Access changes nothing:
    /// iCloud Drive counts as allowed.
    @MainActor private func appConfig(_ tree: TestTree) async throws -> IndexConfig {
        var config = await FileIndex.over(tree, following: try Prefs.isolated(), key: SymmetricKey(size: .bits256)).currentConfig()
        config.excluded.remove(tree.url("home/Library/Mobile Documents").path)
        return config
    }

    /// As earlier versions configured it, with nothing in the Library folder searchable.
    private func earlier(_ config: IndexConfig) -> IndexConfig {
        var config = config
        config.searchable = []
        return config
    }

    private func found(_ text: String, in store: IndexStore, of tree: TestTree) -> Set<String> {
        relative(IndexSearch.run(IndexQuery.parse(text), in: store, limit: 100).hits, to: tree)
    }

    private func relative(_ hits: [IndexHit], to tree: TestTree) -> Set<String> {
        Set(hits.map { String($0.path.dropFirst(tree.root.path.count + 1)) })
    }

    /// Whether each indexed item is hidden or noise, by path.
    private func classification(_ store: IndexStore) -> [String: UInt16] {
        store.read { store in
            var result: [String: UInt16] = [:]
            var folders = store.roots.map(\.id)
            while let folder = folders.popLast() {
                result[store.path(of: folder)] = store.flags[Int(folder)] & (IndexStore.Flag.hidden | IndexStore.Flag.noise)
                folders += store.children(of: folder)
            }
            return result
        }
    }

    /// The same as a scan from scratch classifies it.
    @MainActor private func freshClassification(_ config: IndexConfig) async throws -> [String: UInt16] {
        let scratch = try TestTree()
        var config = config
        config.file = scratch.url("index.sealed")
        return classification(try await Launch(config).store)
    }

    /// macOS hides the Library folder, and what is in a hidden folder is hidden; someone may have made it visible.
    private func hideLibrary(of tree: TestTree, _ hidden: Bool) throws {
        try #require(chflags(tree.url("home/Library").path, hidden ? UInt32(UF_HIDDEN) : 0) == 0)
    }

    private static let homeTree = [
        "Apps/", "home/files/report.pdf", account + "/Invoices/report.pdf", iCloud + "/Taxes/report.pdf",
        // Noise and hidden by themselves, also in a cloud folder.
        account + "/app/package.json", account + "/app/dist/report.pdf", account + "/app/node_modules/pkg/report.pdf",
        iCloud + "/.private/report.pdf",
        // The rest of the Library folder, look-alikes included.
        "home/Library/CloudStorageX/OneDrive-Personal/report.pdf", "home/Library/Caches/OneDrive/report.pdf",
        "home/Library/Mobile Documents/com~apple~CloudDocsX/report.pdf",
        "home/Library/Mobile Documents/iCloud~com~example~app/Documents/report.pdf",
        "home/Library/Containers-old/app/Library/CloudStorage/report.pdf",
    ]

    @MainActor @Test(arguments: [true, false])
    func cloudFoldersAreFoundEverywhereWhileTheRestOfLibraryStaysOut(libraryIsHidden: Bool) async throws {
        let tree = try TestTree(Self.homeTree)
        try hideLibrary(of: tree, libraryIsHidden)
        let store = try await Launch(try await appConfig(tree)).store
        let reports: Set = ["home/files/report.pdf", Self.account + "/Invoices/report.pdf", Self.iCloud + "/Taxes/report.pdf"]
        #expect(found("report.pdf", in: store, of: tree) == reports)
        #expect(found("kind:folder invoices", in: store, of: tree) == [Self.account + "/Invoices"])
        #expect(found("kind:folder taxes", in: store, of: tree) == [Self.iCloud + "/Taxes"])
        #expect(found("kind:folder onedrive", in: store, of: tree) == [Self.account])
        #expect(relative(IndexSearch.recent(in: store, since: 0, limit: 100), to: tree)
            == reports.union([Self.account + "/app/package.json"]))
        #expect(tree.text(Self.account + "/Invoices/report.pdf") == Self.account + "/Invoices/report.pdf")
    }

    @MainActor @Test(arguments: [true, false])
    func whatChangesInACloudFolderIsClassifiedAsAScanWould(libraryIsHidden: Bool) async throws {
        let tree = try TestTree(Self.homeTree)
        try hideLibrary(of: tree, libraryIsHidden)
        let config = try await appConfig(tree)
        let launch = try await Launch(config)
        let account = try #require(launch.store.read { $0.lookup(tree.url(Self.account).path) })
        try FileManager.default.moveItem(at: tree.url(Self.account + "/Invoices"), to: tree.url(Self.account + "/Bills"))
        try tree.add([Self.account + "/new.pdf", Self.accounts + "/Dropbox/Plans/new.pdf",
                      Self.accounts + "/Dropbox/web/node_modules/pkg/new.pdf", "home/Library/Logs/new.pdf"])
        await launch.refresh([Self.account, Self.accounts, "home/Library", "home/Library/Mobile Documents"].map { tree.url($0).path })
        #expect(found("new.pdf", in: launch.store, of: tree) == [Self.account + "/new.pdf", Self.accounts + "/Dropbox/Plans/new.pdf"])
        #expect(found("kind:folder bills", in: launch.store, of: tree) == [Self.account + "/Bills"])
        #expect(found("kind:folder invoices", in: launch.store, of: tree) == [])
        #expect(classification(launch.store) == (try await freshClassification(config)))
        // Listing the folders that hold the cloud folders leaves those in place instead of reading them again.
        #expect(launch.store.read { $0.lookup(tree.url(Self.account).path) } == account)

        launch.changes.withLock { $0 = [] }
        try Data("a longer report".utf8).write(to: tree.url(Self.account + "/new.pdf"))
        await launch.refresh([tree.url(Self.account).path])
        #expect(launch.changes.withLock { $0.contains { $0.affectsSearch && $0.affectsRecents } })
        launch.changes.withLock { $0 = [] }
        try Data("a longer report".utf8).write(to: tree.url("home/Library/Logs/new.pdf"))
        await launch.refresh([tree.url("home/Library/Logs").path])
        #expect(launch.changes.withLock { $0.contains { $0.hasChanges } && !$0.contains { $0.affectsSearch } })
    }

    @MainActor @Test(arguments: [true, false])
    func anIndexSavedByAnEarlierVersionIsCorrectedAtLaunchWithoutReadingAnything(libraryIsHidden: Bool) async throws {
        let tree = try TestTree(Self.homeTree)
        try hideLibrary(of: tree, libraryIsHidden)
        let config = try await appConfig(tree)
        let old = try await Launch(earlier(config))
        #expect(found("report.pdf", in: old.store, of: tree) == ["home/files/report.pdf"])
        await old.save()

        let updated = try await Launch(config)
        #expect(updated.phases.scans == 0 && updated.reads.withLock { $0 }.isEmpty)
        #expect(updated.changes.withLock { $0.count } == 1)
        #expect(classification(updated.store) == (try await freshClassification(config)))
        await updated.save()

        let next = try await Launch(config)
        #expect(next.phases.scans == 0 && next.reads.withLock { $0 }.isEmpty)
        #expect(next.changes.withLock { $0 }.isEmpty, "the correction was saved")
        #expect(found("report.pdf", in: next.store, of: tree)
            == ["home/files/report.pdf", Self.account + "/Invoices/report.pdf", Self.iCloud + "/Taxes/report.pdf"])
    }

    @MainActor @Test func aFolderNoLongerSearchableBecomesNoiseWhenWhatHoldsItIsRead() async throws {
        let tree = try TestTree(Self.homeTree)
        try hideLibrary(of: tree, true)
        let config = try await appConfig(tree)
        let launch = try await Launch(config)
        await launch.update(earlier(config))
        await launch.refresh(["home/Library", "home/Library/Mobile Documents"].map { tree.url($0).path })
        #expect(found("report.pdf", in: launch.store, of: tree) == ["home/files/report.pdf"])
        #expect(classification(launch.store) == (try await freshClassification(earlier(config))))
    }

    @MainActor @Test func anExcludedCloudFolderStaysOutUntilItIsAllowed() async throws {
        let tree = try TestTree(Self.homeTree)
        try hideLibrary(of: tree, true)
        let allowed = try await appConfig(tree)
        let config = {
            var config = allowed
            config.excluded.formUnion([Self.accounts, "home/Library/Mobile Documents"].map { tree.url($0).path })
            return config
        }()
        let launch = try await Launch(config)
        await launch.refresh([tree.url("home/Library").path])
        #expect(found("report.pdf", in: launch.store, of: tree) == ["home/files/report.pdf"])
        #expect(!launch.reads.withLock { $0 }.contains { config.leavesOut($0) })
        #expect(classification(launch.store) == (try await freshClassification(config)))

        await launch.update(allowed)
        #expect(found("report.pdf", in: launch.store, of: tree)
            == ["home/files/report.pdf", Self.account + "/Invoices/report.pdf", Self.iCloud + "/Taxes/report.pdf"])
        #expect(classification(launch.store) == (try await freshClassification(allowed)))
    }

    @MainActor @Test func aFolderOnlyInTheCloudIsFoundByNameAndStaysUnread() async throws {
        let tree = try TestTree(Self.homeTree)
        let config = try await appConfig(tree)
        let invoices = tree.url(Self.account + "/Invoices").path
        let old = try await Launch(earlier(config), onlyInTheCloud: [invoices])
        await old.save()
        let launch = try await Launch(config, onlyInTheCloud: [invoices])
        #expect(launch.reads.withLock { $0 }.isEmpty)
        #expect(found("kind:folder invoices", in: launch.store, of: tree) == [Self.account + "/Invoices"])
        let id = try #require(launch.store.read { $0.lookup(invoices) })
        #expect(launch.store.read { $0.flags[Int(id)] & IndexStore.Flag.unreadDirectory != 0 && $0.children(of: id).isEmpty })
    }
}
