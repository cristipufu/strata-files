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

struct WorkspaceTests {
    private func plan(_ workspace: Workspace, existing: Set<String>) -> WorkspacePlan {
        WorkspacePlan(workspace) { existing.contains($0) }
    }

    @Test func workspacesSavedBeforeViewsWereKeptStillOpen() throws {
        let json = #"[{"name":"Old","tabs":[["/a"],["/b","/c"]]}]"#
        let decoded = try JSONDecoder().decode([Workspace].self, from: Data(json.utf8))
        #expect(decoded.count == 1)
        #expect(decoded[0].modes == nil && decoded[0].saved == nil && decoded[0].shares == nil)
        #expect(decoded[0].mode(tab: 1, pane: 1) == nil)
        let opened = plan(decoded[0], existing: ["/a", "/b", "/c"])
        #expect(opened.tabs.map { $0.map(\.path) } == [["/a"], ["/b", "/c"]])
        #expect(opened.tabs[1][1].mode == nil)
        #expect(decoded[0].paneTabs == nil && decoded[0].backgroundTabs(tab: 1, pane: 1) == nil)
        #expect(opened.tabs.joined().allSatisfy { $0.before.isEmpty && $0.after.isEmpty })
    }

    @Test func aWorkspaceWithoutPaneTabsEncodesAsBefore() throws {
        let navigation = SavedNavigation(current: SavedDestination(kind: "recents"),
                                         back: [SavedDestination(kind: "folder", path: "/before")])
        var workspace = Workspace(name: "Site", tabs: [["/a", "/b"], ["/c"]], modes: [[1, 2], [0]],
                                  saved: Date(timeIntervalSinceReferenceDate: 1000), shares: ["/Volumes/NAS": "smb://nas/s"],
                                  navigation: [[navigation, SavedNavigation()], [SavedNavigation()]], activePanes: [1, 0],
                                  selectedTab: 1)
        workspace.frame = SavedWindowFrame(CGRect(x: 10, y: 20, width: 800, height: 600))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let json = String(decoding: try encoder.encode(workspace), as: UTF8.self)
        #expect(json == #"{"activePanes":[1,0],"frame":[[10,20],[800,600]],"modes":[[1,2],[0]],"name":"Site","#
            + #""navigation":[[{"back":[{"kind":"folder","path":"/before"}],"current":{"kind":"recents"},"forward":[]},"#
            + #"{"back":[],"forward":[]}],[{"back":[],"forward":[]}]],"saved":1000,"selectedTab":1,"#
            + #""shares":{"/Volumes/NAS":"smb://nas/s"},"tabs":[["/a","/b"],["/c"]]}"#)
    }

    @Test func paneTabsRoundTrip() throws {
        let history = SavedNavigation(back: [SavedDestination(kind: "folder", path: "/x")])
        let sides = [SavedPaneTabs(before: [SavedPaneTab(path: "/l1", mode: 2, navigation: history)],
                                   after: [SavedPaneTab(path: "/l3"), SavedPaneTab(path: "/l4", mode: 1)]),
                     SavedPaneTabs(after: [SavedPaneTab(path: "/r2")])]
        let workspace = Workspace(name: "W", tabs: [["/l2", "/r1"]], modes: [[0, 0]], paneTabs: [sides])
        let decoded = try JSONDecoder().decode(Workspace.self, from: JSONEncoder().encode(workspace))
        #expect(decoded == workspace)
        #expect(decoded.backgroundTabs(tab: 0, pane: 0) == sides[0] && decoded.backgroundTabs(tab: 0, pane: 1) == sides[1])
        #expect(decoded.backgroundTabs(tab: 0, pane: 2) == nil && decoded.backgroundTabs(tab: 1, pane: 0) == nil)
        #expect(decoded.allPaths == ["/l2", "/r1", "/l1", "/l3", "/l4", "/r2"])
        #expect(!SavedPaneTabs(after: [SavedPaneTab(path: "/a")]).isEmpty && SavedPaneTabs().isEmpty)
    }

    @Test func aMalformedWindowTabEntryEmptiesOnlyItself() throws {
        let json = #"{"name":"W","tabs":[["/a"],["/b"],["/c"]],"paneTabs":[[{"before":[{"path":"/a0"}]}],17,"#
            + #"[{"after":[{"path":"/c1"}]}]]}"#
        let workspace = try JSONDecoder().decode(Workspace.self, from: Data(json.utf8))
        #expect(workspace.backgroundTabs(tab: 0, pane: 0) == SavedPaneTabs(before: [SavedPaneTab(path: "/a0")]))
        #expect(workspace.backgroundTabs(tab: 1, pane: 0) == nil)
        #expect(workspace.backgroundTabs(tab: 2, pane: 0) == SavedPaneTabs(after: [SavedPaneTab(path: "/c1")]))
    }

    @Test func anInvalidPaneTabIsDroppedAndItsNeighboursKept() throws {
        let json = #"{"name":"W","tabs":[["/a","/b"]],"paneTabs":[["x",{"before":[{"path":"/1"},{"path":17},{"mode":1},"#
            + #"{"path":"/2","mode":"x","navigation":5}],"after":"broken"}]]}"#
        let workspace = try JSONDecoder().decode(Workspace.self, from: Data(json.utf8))
        #expect(workspace.tabs == [["/a", "/b"]])
        #expect(workspace.backgroundTabs(tab: 0, pane: 0) == SavedPaneTabs())
        // A history that can't be read is an empty one, as `SavedNavigation` reads it anywhere.
        #expect(workspace.backgroundTabs(tab: 0, pane: 1) == SavedPaneTabs(before: [SavedPaneTab(path: "/1"),
                                                                                     SavedPaneTab(path: "/2", navigation: SavedNavigation())]))
    }

    @Test func paneTabsOfTheWrongShapeOpenTheWindowTabWithoutThem() throws {
        let string = #"{"name":"W","tabs":[["/a"]],"paneTabs":"x"}"#
        let wrong = try JSONDecoder().decode(Workspace.self, from: Data(string.utf8))
        #expect(wrong.tabs == [["/a"]] && wrong.backgroundTabs(tab: 0, pane: 0) == nil)
        let short = #"{"name":"W","tabs":[["/a"],["/b"]],"paneTabs":[[{"after":[{"path":"/a1"}]}]]}"#
        let fewer = try JSONDecoder().decode(Workspace.self, from: Data(short.utf8))
        #expect(fewer.backgroundTabs(tab: 0, pane: 0) == SavedPaneTabs(after: [SavedPaneTab(path: "/a1")]))
        #expect(fewer.backgroundTabs(tab: 1, pane: 0) == nil)
        let opened = plan(fewer, existing: ["/a", "/a1", "/b"])
        #expect(opened.tabs.map { $0.map(\.path) } == [["/a"], ["/b"]])
        #expect(opened.tabs[0][0].after.map(\.path) == ["/a1"] && opened.tabs[1][0].after.isEmpty)
    }

    /// One side's tabs for a two-pane window tab, or three sides: which side is whose can't be told, so that entry is
    /// read as unreadable and the window tab next to it keeps its own, decoded, planned and bounded alike.
    @Test(arguments: [#"[{"after":[{"path":"/a1"}]}]"#,
                      #"[{"after":[{"path":"/a1"}]},{"after":[{"path":"/b1"}]},{"after":[{"path":"/x1"}]}]"#])
    func anEntryWithAnotherNumberOfSidesThanItsTabHasPanesEmptiesOnlyItself(entry: String) throws {
        let json = #"{"name":"W","tabs":[["/a","/b"],["/c","/d"]],"paneTabs":["# + entry
            + #",[{"before":[{"path":"/c0"}]},{"after":[{"path":"/d1"}]}]]}"#
        let neighbour = [SavedPaneTabs(before: [SavedPaneTab(path: "/c0")]), SavedPaneTabs(after: [SavedPaneTab(path: "/d1")])]
        let workspace = try JSONDecoder().decode(Workspace.self, from: Data(json.utf8))
        #expect(workspace.backgroundTabs(tab: 0, pane: 0) == nil && workspace.backgroundTabs(tab: 0, pane: 1) == nil)
        #expect(workspace.backgroundTabs(tab: 1, pane: 0) == neighbour[0] && workspace.backgroundTabs(tab: 1, pane: 1) == neighbour[1])
        // No folder of the unreadable entry is looked at when the workspace opens.
        #expect(workspace.allPaths == ["/a", "/b", "/c", "/d", "/c0", "/d1"])

        let opened = plan(workspace, existing: ["/a", "/b", "/c", "/d", "/a1", "/b1", "/x1", "/c0", "/d1"])
        #expect(opened.tabs.map { $0.map(\.path) } == [["/a", "/b"], ["/c", "/d"]])
        #expect(opened.tabs[0].allSatisfy { $0.before.isEmpty && $0.after.isEmpty })
        #expect(opened.tabs[1].map { ($0.before + $0.after).map(\.path) } == [["/c0"], ["/d1"]])

        let data = Data(("[" + json + "]").utf8)
        let session = try #require(SessionStorage.decode(data)?.first)
        #expect(session.paneTabs == [[SavedPaneTabs(), SavedPaneTabs()], neighbour])
        #expect(data == Data(("[" + json + "]").utf8))
    }

    @Test func roundTripsEverything() throws {
        let workspace = Workspace(name: "Site", tabs: [["/a", "/b"]], modes: [[1, 2]], saved: Date(timeIntervalSince1970: 1000),
                                  shares: ["/Volumes/NAS": "smb://nas.local/share"])
        let decoded = try JSONDecoder().decode(Workspace.self, from: JSONEncoder().encode(workspace))
        #expect(decoded == workspace)
    }

    @Test func missingFoldersAreLeftOutAndTabsWithNoneGo() {
        let workspace = Workspace(name: "W", tabs: [["/gone"], ["/a", "/gone2"], ["/gone3", "/b"]], modes: [[0], [1, 2], [3, 4]])
        let opened = plan(workspace, existing: ["/a", "/b"])
        #expect(opened.tabs.map { $0.map(\.path) } == [["/a"], ["/b"]])
        // The pane left keeps its own view.
        #expect(opened.tabs.map { $0.map(\.mode) } == [[1], [4]])
        #expect(opened.missing == ["/gone", "/gone2", "/gone3"])
        #expect(opened.shares.isEmpty)
    }

    @Test func foldersOnAShareThatIsntConnectedWaitForIt() {
        let workspace = Workspace(name: "W", tabs: [["/Volumes/NAS/Projects/site", "/Users/me"]], modes: [[0, 1]],
                                  shares: ["/Volumes/NAS": "smb://nas.local/share"])
        let opened = plan(workspace, existing: ["/Users/me"])
        #expect(opened.tabs.count == 1)
        #expect(opened.tabs[0][0].waiting == WaitingFolder(path: "/Volumes/NAS/Projects/site", mode: 0, mountPoint: "/Volumes/NAS",
                                                           address: "smb://nas.local/share"))
        #expect(opened.tabs[0][1].waiting == nil)
        #expect(opened.shares == ["/Volumes/NAS": "smb://nas.local/share"])
        #expect(opened.missing.isEmpty)
    }

    @Test func aFolderGoneFromAConnectedShareIsMissing() {
        let workspace = Workspace(name: "W", tabs: [["/Volumes/NAS/old"]], shares: ["/Volumes/NAS": "smb://nas.local/share"])
        let opened = plan(workspace, existing: ["/Volumes/NAS"])
        #expect(opened.tabs.isEmpty)
        #expect(opened.missing == ["/Volumes/NAS/old"])
        #expect(opened.shares.isEmpty)
    }

    @Test func sharesMatchWholePathComponentsOnly() {
        let workspace = Workspace(name: "W", tabs: [["/Volumes/NAS2/x"]], shares: ["/Volumes/NAS": "smb://nas.local/share"])
        #expect(workspace.share(for: "/Volumes/NAS2/x") == nil)
        #expect(workspace.share(for: "/Volumes/NAS")?.mountPoint == "/Volumes/NAS")
        // Not on the share: on a disk that isn't connected.
        #expect(plan(workspace, existing: []).offline == ["/Volumes/NAS2/x"])
    }

    @Test func foldersOnADiskThatIsntConnectedAreKeptNotMissing() {
        let workspace = Workspace(name: "W", tabs: [["/Volumes/Backup/2026", "/a"], ["/Volumes/Backup"]], modes: [[2, 1], [3]])
        let opened = plan(workspace, existing: ["/a"])
        #expect(opened.missing.isEmpty)
        #expect(opened.offline == ["/Volumes/Backup/2026", "/Volumes/Backup"])
        #expect(opened.tabs.count == 2)
        #expect(opened.tabs[0][0].waiting == WaitingFolder(path: "/Volumes/Backup/2026", mode: 2))
        #expect(opened.tabs[1][0].waiting?.mountPoint == nil)
        // The disk is there but the folder isn't: gone.
        let gone = plan(workspace, existing: ["/a", "/Volumes/Backup"])
        #expect(gone.missing == ["/Volumes/Backup/2026"])
        #expect(gone.offline.isEmpty)
    }

    @Test func serverFoldersWaitForTheirServer() {
        let copy = "/Users/me/Library/Caches/dev.strata.app/Servers.noindex/0B5E6C2A-0000-0000-0000-000000000000/srv/app"
        let workspace = Workspace(name: "W", tabs: [[copy, "/a"]], modes: [[2, 1]])
        let opened = WorkspacePlan(workspace, exists: { $0 == "/a" }, server: { $0 == copy ? "0B5E6C2A-0000-0000-0000-000000000000" : nil })
        #expect(opened.tabs.count == 1)
        #expect(opened.tabs[0][0].waiting == WaitingFolder(path: copy, mode: 2, server: "0B5E6C2A-0000-0000-0000-000000000000"))
        #expect(opened.tabs[0][1].waiting == nil)
        #expect(opened.missing.isEmpty && opened.offline.isEmpty && opened.shares.isEmpty)
    }

    @Test func volumeOfAPath() {
        #expect(DiskOfPath.volume(of: "/Volumes/Backup/2026") == "/Volumes/Backup")
        #expect(DiskOfPath.volume(of: "/Volumes/Backup") == "/Volumes/Backup")
        #expect(DiskOfPath.volume(of: "/Volumes") == nil)
        #expect(DiskOfPath.volume(of: "/Users/me") == nil)
    }

    /// Reads are kept apart by disk; a cloud storage account in your home's Library, or iCloud Drive, answers through
    /// its own provider, so it counts as one, and a folder elsewhere that's merely named so doesn't.
    @Test func diskOfAPath() {
        let home = "/Users/me"
        #expect(DiskOfPath.of("/Volumes/Share/a/b", home: home) == "/Volumes/Share")
        #expect(DiskOfPath.of("/Users/me/Library/CloudStorage/OneDrive-Work/Docs/a.docx", home: home)
            == "/Users/me/Library/CloudStorage/OneDrive-Work")
        #expect(DiskOfPath.of("/Users/me/Library/CloudStorage/Dropbox", home: home)
            == "/Users/me/Library/CloudStorage/Dropbox")
        #expect(DiskOfPath.of("/Users/me/Library/Mobile Documents/com~apple~CloudDocs/a", home: home)
            == "/Users/me/Library/Mobile Documents")
        #expect(DiskOfPath.of("/Users/me/Library/Mobile Documents/iCloud~com~app/b", home: home)
            == "/Users/me/Library/Mobile Documents")
        #expect(DiskOfPath.of("/Users/me/src/Library/CloudStorage/x", home: home) == "/")
        #expect(DiskOfPath.of("/Users/me/Documents/a", home: home) == "/")
        #expect(DiskOfPath.of("/Users/me/Library/CloudStorage/Box/a", home: "/Users/me/")
            == "/Users/me/Library/CloudStorage/Box")
        #expect(DiskOfPath.of("/Volumes", home: home) == "/")
        // A disk mounted outside /Volumes counts as its own, by the innermost mount point it's under, never a look-alike.
        let mounts: Set<String> = ["/", "/Users/me/mnt/server", "/Users/me/mnt/server/inner", "/net/nas"]
        #expect(DiskOfPath.of("/Users/me/mnt/server/a", home: home, mounts: mounts) == "/Users/me/mnt/server")
        #expect(DiskOfPath.of("/Users/me/mnt/server/inner/b", home: home, mounts: mounts) == "/Users/me/mnt/server/inner")
        #expect(DiskOfPath.of("/Users/me/mnt/serverless/a", home: home, mounts: mounts) == "/")
        #expect(DiskOfPath.of("/net/nas", home: home, mounts: mounts) == "/net/nas")
        #expect(DiskOfPath.of("/Volumes/Share/a", home: home, mounts: mounts) == "/Volumes/Share")
    }

    @Test func theInnermostShareWins() {
        let workspace = Workspace(name: "W", tabs: [], shares: ["/Volumes/A": "smb://a/x", "/Volumes/A/B": "smb://b/y"])
        #expect(workspace.share(for: "/Volumes/A/B/c")?.address == "smb://b/y")
        #expect(workspace.share(for: "/Volumes/A/c")?.address == "smb://a/x")
    }

    @Test func aShareMountedElsewhereMovesItsFolders() {
        #expect(WorkspacePlan.path("/Volumes/NAS/Projects", from: "/Volumes/NAS", to: "/Volumes/NAS-1") == "/Volumes/NAS-1/Projects")
        #expect(WorkspacePlan.path("/Volumes/NAS", from: "/Volumes/NAS", to: "/Volumes/NAS-1/") == "/Volumes/NAS-1")
        #expect(WorkspacePlan.path("/Volumes/NASX/a", from: "/Volumes/NAS", to: "/Volumes/NAS-1") == "/Volumes/NASX/a")
    }

    @Test func removingFoldersKeepsViewsAndShares() {
        let workspace = Workspace(name: "W", tabs: [["/a", "/Volumes/NAS/x"], ["/gone"]], modes: [[1, 2], [3]],
                                  saved: Date(timeIntervalSince1970: 5), shares: ["/Volumes/NAS": "smb://nas/s"])
        let pruned = workspace.removing(["/gone"])
        #expect(pruned.tabs == [["/a", "/Volumes/NAS/x"]])
        #expect(pruned.modes == [[1, 2]])
        #expect(pruned.shares == ["/Volumes/NAS": "smb://nas/s"])
        let noShare = workspace.removing(["/Volumes/NAS/x", "/gone"])
        #expect(noShare.tabs == [["/a"]])
        #expect(noShare.modes == [[1]])
        #expect(noShare.shares == nil)
        #expect(noShare.saved == workspace.saved)
    }

    private func history(_ path: String) -> SavedNavigation {
        SavedNavigation(back: [SavedDestination(kind: "folder", path: path)])
    }

    /// Left side: /l1 /l2 [/l3] /l4, right side: [/r1] /r2; the second window tab: [/t].
    private var tabbed: Workspace {
        Workspace(name: "W", tabs: [["/l3", "/r1"], ["/t"]], modes: [[3, 1], [0]],
                  navigation: [[history("/l3-back"), history("/r1-back")], [history("/t-back")]], activePanes: [0, 0],
                  paneTabs: [[SavedPaneTabs(before: [SavedPaneTab(path: "/l1", mode: 1), SavedPaneTab(path: "/l2", mode: 2, navigation: history("/l2-back"))],
                                            after: [SavedPaneTab(path: "/l4", mode: 4, navigation: history("/l4-back"))]),
                              SavedPaneTabs(after: [SavedPaneTab(path: "/r2", mode: 2)])],
                             [SavedPaneTabs()]])
    }

    @Test func removingABackgroundTabKeepsThePaneAndItsOtherTabs() {
        let pruned = tabbed.removing(["/l2", "/r2"])
        #expect(pruned.tabs == [["/l3", "/r1"], ["/t"]])
        #expect(pruned.modes == [[3, 1], [0]])
        #expect(pruned.navigation == tabbed.navigation)
        #expect(pruned.backgroundTabs(tab: 0, pane: 0) == SavedPaneTabs(before: [SavedPaneTab(path: "/l1", mode: 1)],
                                                                         after: [SavedPaneTab(path: "/l4", mode: 4, navigation: history("/l4-back"))]))
        #expect(pruned.backgroundTabs(tab: 0, pane: 1) == SavedPaneTabs())
        // Nothing left in the background: saved as a workspace without pane tabs.
        #expect(tabbed.removing(["/l1", "/l2", "/l4", "/r2"]).paneTabs == nil)
    }

    @Test func removingTheShownFolderGivesItsPlaceToTheRightNeighbourElseTheLeft() {
        let right = tabbed.removing(["/l3"])
        #expect(right.tabs == [["/l4", "/r1"], ["/t"]])
        #expect(right.modes == [[4, 1], [0]])
        #expect(right.history(tab: 0, pane: 0) == history("/l4-back"))
        #expect(right.activePanes == [0, 0])
        #expect(right.backgroundTabs(tab: 0, pane: 0) == SavedPaneTabs(before: [SavedPaneTab(path: "/l1", mode: 1),
                                                                                 SavedPaneTab(path: "/l2", mode: 2, navigation: history("/l2-back"))]))
        let left = tabbed.removing(["/l3", "/l4"])
        #expect(left.tabs == [["/l2", "/r1"], ["/t"]])
        #expect(left.modes == [[2, 1], [0]] && left.history(tab: 0, pane: 0) == history("/l2-back"))
        #expect(left.backgroundTabs(tab: 0, pane: 0) == SavedPaneTabs(before: [SavedPaneTab(path: "/l1", mode: 1)]))
        let without = tabbed.removing(["/r1"])
        #expect(without.tabs == [["/l3", "/r2"], ["/t"]] && without.modes == [[3, 2], [0]])
        #expect(without.history(tab: 0, pane: 1) == SavedNavigation())
    }

    @Test func removingAWindowTabKeepsPaneTabsAligned() {
        let workspace = Workspace(name: "W", tabs: [["/gone"], ["/b"]], modes: [[0], [1]], selectedTab: 1,
                                  paneTabs: [[SavedPaneTabs()], [SavedPaneTabs(after: [SavedPaneTab(path: "/b1")])]])
        let pruned = workspace.removing(["/gone"])
        #expect(pruned.tabs == [["/b"]] && pruned.selectedTab == 0)
        #expect(pruned.backgroundTabs(tab: 0, pane: 0) == SavedPaneTabs(after: [SavedPaneTab(path: "/b1")]))
        let side = tabbed.removing(["/l1", "/l2", "/l3", "/l4"])
        #expect(side.tabs == [["/r1"], ["/t"]] && side.modes == [[1], [0]])
        #expect(side.backgroundTabs(tab: 0, pane: 0) == SavedPaneTabs(after: [SavedPaneTab(path: "/r2", mode: 2)]))
    }

    @Test func aShareUsedOnlyByABackgroundTabKeepsItsAddress() {
        let workspace = Workspace(name: "W", tabs: [["/a"]], shares: ["/Volumes/NAS": "smb://nas/s", "/Volumes/Old": "smb://old/s"],
                                  paneTabs: [[SavedPaneTabs(after: [SavedPaneTab(path: "/Volumes/NAS/x"), SavedPaneTab(path: "/b")])]])
        #expect(workspace.removing(["/b"]).shares == ["/Volumes/NAS": "smb://nas/s"])
        #expect(workspace.removing(["/Volumes/NAS/x"]).shares == nil)
    }

    @Test func planningKeepsEachPanesTabsInOrder() {
        let opened = plan(tabbed, existing: ["/l1", "/l2", "/l3", "/l4", "/r1", "/r2", "/t"])
        #expect(opened.missing.isEmpty && opened.offline.isEmpty && opened.shares.isEmpty)
        let left = opened.tabs[0][0]
        #expect(left.path == "/l3" && left.mode == 3 && left.active)
        #expect(left.before.map(\.path) == ["/l1", "/l2"] && left.before.map(\.mode) == [1, 2])
        #expect(left.before.map(\.navigation) == [nil, history("/l2-back")])
        #expect(left.after.map(\.path) == ["/l4"] && left.after[0].mode == 4 && left.after[0].navigation == history("/l4-back"))
        #expect(left.before.allSatisfy { !$0.active && $0.waiting == nil } && !left.after[0].active)
        #expect(opened.tabs[0][1].after.map(\.path) == ["/r2"] && opened.tabs[0][1].before.isEmpty)
        #expect(opened.tabs[1][0].before.isEmpty && opened.tabs[1][0].after.isEmpty)
    }

    @Test func planningDropsAMissingBackgroundTab() {
        let opened = plan(tabbed, existing: ["/l1", "/l3", "/l4", "/r1", "/r2", "/t"])
        #expect(opened.missing == ["/l2"])
        #expect(opened.tabs[0][0].path == "/l3")
        #expect(opened.tabs[0][0].before.map(\.path) == ["/l1"] && opened.tabs[0][0].after.map(\.path) == ["/l4"])
    }

    @Test func aMissingShownFolderGivesItsPlaceToTheRightNeighbourElseTheLeft() {
        let right = plan(tabbed, existing: ["/l1", "/l2", "/l4", "/r1", "/r2", "/t"])
        #expect(right.missing == ["/l3"])
        let promoted = right.tabs[0][0]
        #expect(promoted.path == "/l4" && promoted.mode == 4 && promoted.navigation == history("/l4-back") && promoted.active)
        #expect(promoted.before.map(\.path) == ["/l1", "/l2"] && promoted.after.isEmpty)
        let left = plan(tabbed, existing: ["/l1", "/l2", "/r1", "/r2", "/t"])
        #expect(left.missing == ["/l3", "/l4"])
        #expect(left.tabs[0][0].path == "/l2" && left.tabs[0][0].mode == 2 && left.tabs[0][0].active)
        #expect(left.tabs[0][0].before.map(\.path) == ["/l1"] && left.tabs[0][0].after.isEmpty)
        // The right side was not the active one, and its promoted tab isn't either.
        let other = plan(tabbed, existing: ["/l3", "/r2", "/t"])
        #expect(other.tabs[0][1].path == "/r2" && !other.tabs[0][1].active && other.tabs[0][0].active)
    }

    @Test func aSideWithNoTabLeftIsDroppedAndAWindowTabWithOneOpens() {
        let side = plan(tabbed, existing: ["/r1", "/r2", "/t"])
        #expect(side.tabs.map { $0.map(\.path) } == [["/r1"], ["/t"]])
        #expect(side.missing == ["/l1", "/l2", "/l3", "/l4"])
        let shownGone = plan(tabbed, existing: ["/r2"])
        #expect(shownGone.tabs.map { $0.map(\.path) } == [["/r2"]])
        #expect(shownGone.tabs[0][0].before.isEmpty && shownGone.tabs[0][0].after.isEmpty)
    }

    @Test func backgroundTabsWaitForTheirShareDiskOrServer() {
        let copy = "/Users/me/Library/Caches/dev.strata.app/Servers.noindex/0B5E6C2A-0000-0000-0000-000000000000/srv/app"
        let workspace = Workspace(name: "W", tabs: [["/a"]], shares: ["/Volumes/NAS": "smb://nas.local/share"],
                                  paneTabs: [[SavedPaneTabs(before: [SavedPaneTab(path: "/Volumes/NAS/site", mode: 1)],
                                                            after: [SavedPaneTab(path: "/Volumes/Backup/2026", mode: 2),
                                                                    SavedPaneTab(path: copy, mode: 3)])]])
        let opened = WorkspacePlan(workspace, exists: { $0 == "/a" }, server: { $0 == copy ? "0B5E6C2A-0000-0000-0000-000000000000" : nil })
        let pane = opened.tabs[0][0]
        #expect(pane.waiting == nil)
        #expect(pane.before.map(\.waiting) == [WaitingFolder(path: "/Volumes/NAS/site", mode: 1, mountPoint: "/Volumes/NAS",
                                                              address: "smb://nas.local/share")])
        #expect(pane.after.map(\.waiting) == [WaitingFolder(path: "/Volumes/Backup/2026", mode: 2),
                                              WaitingFolder(path: copy, mode: 3, server: "0B5E6C2A-0000-0000-0000-000000000000")])
        #expect(opened.shares == ["/Volumes/NAS": "smb://nas.local/share"])
        #expect(opened.offline == ["/Volumes/Backup/2026"] && opened.missing.isEmpty)
    }

    @Test func removingFromAWorkspaceWithoutViewsKeepsItWithout() {
        let workspace = Workspace(name: "W", tabs: [["/a", "/b"]])
        #expect(workspace.removing(["/b"]).modes == nil)
    }

    @Test func onlyTwoPanesATab() {
        let workspace = Workspace(name: "W", tabs: [["/a", "/b", "/c"]])
        #expect(plan(workspace, existing: ["/a", "/b", "/c"]).tabs[0].count == 2)
    }

    @Test func dualPaneAndModes() {
        #expect(Workspace(name: "W", tabs: [["/a"], ["/b", "/c"]]).isDualPane)
        #expect(!Workspace(name: "W", tabs: [["/a"], ["/b"]]).isDualPane)
        let workspace = Workspace(name: "W", tabs: [["/a"]], modes: [[3]])
        #expect(workspace.mode(tab: 0, pane: 0) == 3)
        #expect(workspace.mode(tab: 0, pane: 1) == nil)
        #expect(workspace.mode(tab: 5, pane: 0) == nil)
    }
}
