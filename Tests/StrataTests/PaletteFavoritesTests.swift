import AppKit
import Testing
@testable import Strata
@testable import StrataFiles
@testable import StrataIndex
@testable import StrataModel
import StrataSupport

/// ⌘K finds the sidebar's favorites by the name shown or by their path, and Return takes the active pane there.
@MainActor struct PaletteFavoritesTests {
    private final class Fixture {
        let environment: IndependentEnvironment
        let window: BrowserWindowController

        var services: BrowserServices { environment.services }

        /// Spelled as Places saves a favorite and Frecency a visit: the same folder, listed once.
        static func path(_ tree: TestTree, _ name: String) -> String { tree.url(name).lexicallyStandardized.path }

        /// `names`: what the places read says Finder calls a folder.
        init(_ tree: TestTree, favorites: [String], location: String = "start", names: [String: String] = [:],
             missing: [String] = [], listed: Bool = false) async throws {
            _ = NSApplication.shared
            let named = Dictionary(uniqueKeysWithValues: names.map { (FilePathKey(Self.path(tree, $0.key)), $0.value) })
            let gone = Set(missing.map { FilePathKey(Self.path(tree, $0)) })
            environment = try IndependentEnvironment(readPlaces: { paths in
                var snapshot = PlaceChecks.Snapshot()
                snapshot.names = named
                snapshot.folders = Set(paths.map(FilePathKey.init)).subtracting(gone)
                snapshot.missing = gone
                return snapshot
            })
            // `listed`: spelled as a folder read spells its items.
            environment.preferences.favoritePaths = favorites.map { listed ? tree.url($0).path : Self.path(tree, $0) }
            window = BrowserWindowController(location: tree.url(location), secondPane: tree.url("other"),
                                             services: environment.services)
            window.split.splitView.autosaveName = nil
            window.window?.setFrameAutosaveName("")
            for pane in window.panes { await pane.browser.directoryReads.task?.value }
            services.places.refresh()
            await services.places.task?.value
        }

        /// ⌘K as typed, without putting the panel on screen.
        func type(_ query: String) throws -> CommandPalette {
            let palette = window.palette
            palette.prepare(items: window.paletteItems())
            let field = try field(of: palette)
            field.stringValue = query
            palette.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
            return palette
        }

        func pressReturn(in palette: CommandPalette) throws {
            _ = palette.control(try field(of: palette), textView: NSTextView(),
                                doCommandBy: #selector(NSResponder.insertNewline(_:)))
        }

        func open(_ query: String) throws {
            try pressReturn(in: type(query))
        }

        /// The rows ⌘K lists for `query`, the index's `hits` merged in.
        func rows(_ query: String, hits: [PaletteItem] = []) async -> [PaletteItem] {
            let ranker = PaletteRanker()
            ranker.source = window.paletteItems()
            ranker.lateItems = { _ in hits }
            ranker.rank(query)
            await ranker.late?.value
            return ranker.results.map(\.item)
        }

        private func field(of palette: CommandPalette) throws -> NSTextField {
            func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
            let root = try #require(palette.panel.contentView)
            return try #require(descendants(root).compactMap { $0 as? NSTextField }.first { $0.isEditable })
        }

        func close() {
            window.palette.close()
            window.close()
            window.window?.contentViewController = nil
        }
    }

    private static let layout = ["start/", "other/", "Quokka/Zebrafinch/", "Quokka/note.txt"]

    private func isAt(_ pane: Pane, _ tree: TestTree, _ path: String) -> Bool {
        guard case .folder(let url) = pane.destination else { return false }
        return url.lexicallyStandardized.path == tree.url(path).lexicallyStandardized.path
    }

    @Test func returnOpensAFavoriteFoundByItsShownNameInTheActivePane() async throws {
        let tree = try TestTree(Self.layout[0], Self.layout[1], Self.layout[2], Self.layout[3])
        let before = tree.snapshot()
        let fixture = try await Fixture(tree, favorites: ["Quokka/Zebrafinch"], names: ["Quokka/Zebrafinch": "Wombat Ledger"])
        defer { fixture.close(); withExtendedLifetime(fixture) {} }
        let left = fixture.window.panes[0], right = fixture.window.panes[1]
        try fixture.open("wombat led")
        #expect(isAt(left, tree, "Quokka/Zebrafinch") && isAt(right, tree, "other"))
        fixture.window.go(.folder(tree.url("start")), in: left)
        fixture.window.activate(right)
        try fixture.open("wombat led")
        #expect(isAt(right, tree, "Quokka/Zebrafinch") && isAt(left, tree, "start"))
        #expect(tree.snapshot() == before)
    }

    /// Visited folders and items of the folder shown are listed by their parent or kind: a favorite still answers to
    /// its whole path.
    @Test(arguments: ["unvisited", "visited", "shown"])
    func aFavoriteIsFoundByItsPath(_ listed: String) async throws {
        let tree = try TestTree(Self.layout[0], Self.layout[1], Self.layout[2], Self.layout[3])
        let before = tree.snapshot()
        let fixture = try await Fixture(tree, favorites: ["Quokka/Zebrafinch"], location: listed == "shown" ? "Quokka" : "start",
                                        listed: listed == "shown")
        defer { fixture.close(); withExtendedLifetime(fixture) {} }
        if listed == "visited" { fixture.services.visits.record(tree.url("Quokka/Zebrafinch")) }
        try fixture.open("quokka/zebra")
        #expect(isAt(fixture.window.pane, tree, "Quokka/Zebrafinch"))
        #expect(tree.snapshot() == before)
    }

    /// A partial absolute path is no path to look up yet, and the favorite's `~/…` spelling doesn't contain it.
    @Test func aPartialAbsolutePathFindsAFavoriteInTheHomeFolder() async throws {
        let tree = try TestTree("start/", "other/")
        let fixture = try await Fixture(tree, favorites: [])
        defer { fixture.close(); withExtendedLifetime(fixture) {} }
        let favorite = Places.home.appending(path: "Quokka-\(UUID())/Zebrafinch")
        fixture.services.preferences.favoritePaths = [favorite.path]
        // Only from the root: the home folder's own name is in every favorite under it.
        #expect(await fixture.rows("users").allSatisfy { $0.url?.path != favorite.path })
        try fixture.open(String(favorite.path.dropLast(5)))
        func arrived() -> Bool {
            if case .folder(let url) = fixture.window.pane.destination { url.path == favorite.path } else { false }
        }
        for _ in 0..<1000 where !arrived() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(arrived())
    }

    /// What the index really scores `query` for these folders, as ⌘K lists its hits.
    private func indexed(_ query: String, folders: [String], in tree: TestTree) -> [PaletteItem] {
        let store = IndexStore(), now = UInt32(Date.now.timeIntervalSince1970)
        store.write { store in
            var ids = ["": store.addRoot(path: Fixture.path(tree, "start"), mtime: now)]
            for folder in folders {
                var path = ""
                for name in folder.split(separator: "/").map(String.init) {
                    let parent = ids[path]!
                    path += "/" + name
                    guard ids[path] == nil else { continue }
                    let item = ScannedItem(nameOffset: 0, nameLength: name.utf8.count, isDirectory: true, isPackage: false,
                                           isSymlink: false, isHidden: false, isMountPoint: false, size: 0, mtime: now)
                    ids[path] = Array(name.utf8).withUnsafeBytes { store.appendChildren([item], nameBuffer: $0, of: parent).lowerBound }
                }
            }
        }
        return IndexSearch.run(IndexQuery.parse(query), in: store, limit: 30).hits.map { hit in
            PaletteItem(title: URL(filePath: hit.path).lastPathComponent, subtitle: "Indexed", icon: NSImage(), kind: .folder,
                        fixedScore: max(0, hit.score - 1000) / 2 + 8, url: URL(filePath: hit.path)) {}
        }
    }

    /// The favorite is Quokka/Zebrafinch; the index also knows a folder of the same shape elsewhere.
    @Test(arguments: [
        ("quokka/zebra", "Elsewhere/Quokka/Zebrafinch", true),
        ("quokka/zebra", "Elsewhere/Quokka/Zebra", false),
        ("quokka/zebrafinch", "Elsewhere/Quokka/Zebrafinch", true),
    ])
    func aFavoriteLeadsItsOwnTierOfIndexHitsForAPath(_ query: String, _ elsewhere: String, _ leads: Bool) async throws {
        let tree = try TestTree(Self.layout[0], Self.layout[1], Self.layout[2], Self.layout[3])
        let fixture = try await Fixture(tree, favorites: ["Quokka/Zebrafinch"])
        defer { fixture.close(); withExtendedLifetime(fixture) {} }
        let favorite = Fixture.path(tree, "Quokka/Zebrafinch")
        // The index holds the favorite too, found by its real path.
        let hits = indexed(query, folders: [elsewhere], in: tree)
        let known = PaletteItem(title: "Zebrafinch", subtitle: "Indexed", icon: NSImage(), kind: .folder,
                                fixedScore: hits.first?.fixedScore, url: URL(filePath: favorite)) {}
        try #require(hits.count == 1)
        let rows = await fixture.rows(query, hits: hits + [known])
        let paths = rows.compactMap { $0.url?.lexicallyStandardized.path }
        #expect((paths.first == favorite) == leads)
        #expect(paths.filter { $0 == favorite }.count == 1)
    }

    @Test func aTrailingSlashAsksForWhatIsInsideAFavorite() async throws {
        let tree = try TestTree("start/", "other/", "Quokka/Zebrafinch/Eggs/")
        let fixture = try await Fixture(tree, favorites: ["Quokka/Zebrafinch"])
        defer { fixture.close(); withExtendedLifetime(fixture) {} }
        let inside = PaletteItem(title: "Eggs", subtitle: "", icon: NSImage(), kind: .folder, fixedScore: 100,
                                 url: tree.url("Quokka/Zebrafinch/Eggs")) {}
        let rows = await fixture.rows("quokka/zebrafinch/", hits: [inside])
        #expect(rows.first?.title == "Eggs")
    }

    /// A match inside a name is weak for both: the favorite still comes first.
    @Test func aFavoriteRanksAboveAnIndexHitAsGoodByName() async throws {
        let tree = try TestTree(Self.layout[0], Self.layout[1], Self.layout[2], Self.layout[3])
        let fixture = try await Fixture(tree, favorites: ["Quokka/Zebrafinch"], names: ["Quokka/Zebrafinch": "Wombat"])
        defer { fixture.close(); withExtendedLifetime(fixture) {} }
        let hits = indexed("omb", folders: ["Elsewhere/Wombat"], in: tree)
        try #require(hits.count == 1)
        let rows = await fixture.rows("omb", hits: hits)
        #expect(rows.first?.url?.lexicallyStandardized.path == Fixture.path(tree, "Quokka/Zebrafinch"))
    }

    @Test func eachWindowFindsOnlyItsOwnFavorites() async throws {
        let tree = try TestTree("start/", "other/", "Quokka/Zebrafinch/", "Numbat/Zebrafinch/")
        let first = try await Fixture(tree, favorites: ["Quokka/Zebrafinch"])
        let second = try await Fixture(tree, favorites: ["Numbat/Zebrafinch"])
        defer { first.close(); second.close(); withExtendedLifetime((first, second)) {} }
        let own = await first.rows("zebrafinch").compactMap(\.url?.lexicallyStandardized.path)
        #expect(own == [tree.url("Quokka/Zebrafinch").lexicallyStandardized.path])
        try second.open("zebrafinch")
        #expect(isAt(second.window.pane, tree, "Numbat/Zebrafinch") && isAt(first.window.pane, tree, "start"))
    }

    /// As in the sidebar: a favorite last found missing isn't listed.
    @Test func aMissingFavoriteIsNotOffered() async throws {
        let tree = try TestTree("start/", "other/")
        let fixture = try await Fixture(tree, favorites: ["Zebrafinch"], missing: ["Zebrafinch"])
        defer { fixture.close(); withExtendedLifetime(fixture) {} }
        #expect(await fixture.rows("zebrafinch").allSatisfy { $0.url?.lastPathComponent != "Zebrafinch" })
    }
}
