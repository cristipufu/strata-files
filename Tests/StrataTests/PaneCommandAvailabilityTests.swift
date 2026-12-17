import AppKit
import Testing
@testable import Strata
@testable import StrataConnections
@testable import StrataFiles
@testable import StrataModel

/// Which of a pane's commands are on, and what Move to Trash is called, decided from facts alone: no window or disk.
@MainActor struct PaneCommandAvailabilityTests {
    private typealias Pane = BrowserViewController
    private let here = URL(fileURLWithPath: "/strata-availability-fixture/a.txt")

    @Test func reloadNeedsAFolderRatherThanAResultsView() {
        let reload = #selector(Pane.reloadFolder(_:))
        var pane = FakePane()
        #expect(answer(reload, pane).isEnabled)
        pane.isShowingResults = true
        #expect(!answer(reload, pane).isEnabled)
        pane.isShowingResults = false
        pane.hasFolder = false
        #expect(!answer(reload, pane).isEnabled)
    }

    @Test func moveToTrashIsOnlyOfferedWhereItCanHappenAndInATrashItPutsBack() {
        let local = answer(#selector(Pane.moveToTrash(_:)), FakePane(selectedEntries: [entry(here)]))
        #expect(local.isEnabled)
        #expect(!answer(#selector(Pane.putBack(_:)), FakePane(selectedEntries: [entry(here)])).isEnabled)
        let trashed = FakePane(isShowingTrash: true, selectedEntries: [entry(Trash.home.appending(path: "a.txt"))])
        let putBack = answer(#selector(Pane.moveToTrash(_:)), trashed)
        #expect(putBack.isEnabled && putBack.title != nil && putBack.title != local.title)
        #expect(answer(#selector(Pane.putBack(_:)), trashed).isEnabled)
        #expect(!answer(#selector(Pane.duplicate(_:)), trashed).isEnabled)
        // Inside a trashed folder, or the Trash itself: nothing to move there, nothing to put back on its own.
        for url in [Trash.home.appending(path: "f/a.txt"), Trash.home] {
            #expect(!answer(#selector(Pane.moveToTrash(_:)), FakePane(selectedEntries: [entry(url)])).isEnabled, "\(url.path)")
            #expect(!answer(#selector(Pane.putBack(_:)), FakePane(selectedEntries: [entry(url)])).isEnabled, "\(url.path)")
        }
        #expect(!answer(#selector(Pane.moveToTrash(_:)), FakePane()).isEnabled)
    }

    @Test func showPackageContentsNeedsExactlyOnePackage() {
        let show = #selector(Pane.showPackageContents(_:))
        let package = FileEntry(url: here.deletingLastPathComponent().appending(path: "Tool.app"), name: "Tool.app", isDirectory: true, isPackage: true,
                                isHidden: false, isSymlink: false, isVolume: false, size: nil, modified: nil, created: nil, added: nil, kind: "",
                                contentType: nil)
        #expect(answer(show, FakePane(selectedEntries: [package])).isEnabled)
        #expect(!answer(show, FakePane()).isEnabled)
        #expect(!answer(show, FakePane(selectedEntries: [entry(here)])).isEnabled)
        #expect(!answer(show, FakePane(selectedEntries: [package, package])).isEnabled)
        #expect(!answer(show, FakePane(selectedEntries: [package, entry(here)])).isEnabled)
    }

    @Test func contentsCommandsRequireAReadySelectionAndRespectItsProvider() {
        let package = FileEntry(url: here.appending(path: "Tool.app"), name: "Tool.app", isDirectory: true, isPackage: true,
                                isHidden: false, isSymlink: false, isVolume: false, size: nil, modified: nil, created: nil,
                                added: nil, kind: "", contentType: nil)
        let zip = entry(here.appending(path: "file.zip"))
        for (command, selection) in [(StrataCommand.showPackageContents, package), (.openArchiveAsFolder, zip)] {
            let ready = FakePane(selectedEntries: [selection])
            #expect(answer(command.action, ready).isEnabled)
            var loading = ready
            loading.isLoadingFolder = true
            var editing = ready
            editing.isEditingText = true
            for pane in [loading, editing] { #expect(!answer(command.action, pane).isEnabled) }
            var server = ready
            server.isOnServer = true
            var copy = ready
            copy.isInContainerCopy = true
            for pane in [server, copy] {
                #expect(answer(command.action, pane).isEnabled == (command.id == StrataCommand.openArchiveAsFolder.id))
            }
        }
        let archive = StrataCommand.openArchiveAsFolder.action
        #expect(!answer(archive, FakePane(selectedEntries: [zip, zip])).isEnabled)
        #expect(!answer(archive, FakePane(selectedEntries: [package])).isEnabled)
    }

    @Test func whileANameIsEditedOrAnotherFolderLoadsTheFileCommandsAreOff() {
        let commands = [#selector(Pane.getInfo(_:)), #selector(Pane.moveToTrash(_:)), #selector(Pane.deleteImmediately(_:)), #selector(Pane.duplicate(_:)),
                        #selector(Pane.newFolder(_:)), #selector(Pane.paste(_:)), #selector(Pane.renameSelection(_:))]
        let ready = FakePane(selectedEntries: [entry(here)], clipboardHasFiles: true)
        for command in commands { #expect(answer(command, ready).isEnabled, "\(command)") }
        var editing = ready
        editing.isEditingText = true
        var loading = ready
        loading.isLoadingFolder = true
        for pane in [editing, loading] {
            for command in commands { #expect(!answer(command, pane).isEnabled, "\(command)") }
            #expect(answer(#selector(Pane.showInFinder(_:)), pane).isEnabled)
        }
    }

    @Test func aReadOnlyCopyChangesNothingAndAServerDeletesForGood() {
        let changes = [#selector(Pane.moveToTrash(_:)), #selector(Pane.deleteImmediately(_:)), #selector(Pane.renameSelection(_:)),
                       #selector(Pane.newFolder(_:)), #selector(Pane.paste(_:)), #selector(Pane.cut(_:)), #selector(Pane.duplicate(_:)),
                       #selector(Pane.compress(_:)), #selector(Pane.compressWithOptions(_:)), #selector(Pane.editTags(_:))]
        let archive = FakePane(isInsideArchive: true, selectedEntries: [entry(here)], clipboardHasFiles: true, canTagSelection: true)
        for command in changes { #expect(!answer(command, archive).isEnabled, "\(command)") }
        #expect(answer(#selector(Pane.copy(_:)), archive).isEnabled)
        // A server's copy is read-only too, but its own commands change the server: Delete… asks, then deletes for good.
        var server = archive
        server.isOnServer = true
        server.serverKind = .sftp
        let delete = answer(#selector(Pane.moveToTrash(_:)), server)
        let moveToTrash = answer(#selector(Pane.moveToTrash(_:)), FakePane(selectedEntries: [entry(here)]))
        #expect(delete.isEnabled && delete.title != nil && delete.title != moveToTrash.title)
        #expect(answer(#selector(Pane.renameSelection(_:)), server).isEnabled)
        #expect(answer(#selector(Pane.paste(_:)), server).isEnabled)
        for command in [#selector(Pane.cut(_:)), #selector(Pane.duplicate(_:)), #selector(Pane.compress(_:)), #selector(Pane.compressWithOptions(_:))] {
            #expect(!answer(command, server).isEnabled, "\(command)")
        }
        server.selectedEntries.append(entry(here.deletingLastPathComponent().appending(path: "b.txt")))
        #expect(!answer(#selector(Pane.renameSelection(_:)), server).isEnabled)
    }

    @Test func bothCompressCommandsRequireALocalSelectionOutsideTheTrash() {
        let volume = FileEntry(url: here, name: "Disk", isDirectory: true, isPackage: false, isHidden: false, isSymlink: false,
                               isVolume: true, size: nil, modified: nil, created: nil, added: nil, kind: "", contentType: nil)
        let ready = FakePane(selectedEntries: [entry(here)])
        var loading = ready, editing = ready, map = ready, server = ready
        loading.isLoadingFolder = true
        editing.isEditingText = true
        map.effectiveMode = .treemap
        server.isOnServer = true
        let trashed = FakePane(selectedEntries: [entry(Trash.home.appending(path: "folder/note"))])
        let disk = FakePane(selectedEntries: [entry(here), volume])
        for command in [StrataCommand.compress, .compressWithOptions] {
            #expect(answer(command.action, ready).isEnabled)
            for unavailable in [FakePane(), loading, editing, map, server, trashed, disk] {
                #expect(!answer(command.action, unavailable).isEnabled)
            }
        }
    }

    @Test func groupingNeedsOneEditableLocalParentAndACompleteSelection() {
        let command = StrataCommand.newFolderWithSelection
        let single = FakePane(selectedEntries: [entry(here, fileNumber: 1)])
        #expect(answer(command.action, single).isEnabled)
        #expect(answer(command.action, single).title?.contains("a.txt") == true)
        let second = here.deletingLastPathComponent().appending(path: "b.txt")
        let pair = FakePane(selectedEntries: [entry(here, fileNumber: 1), entry(second, fileNumber: 2)])
        let unknown = FakePane(selectedEntries: [entry(here, fileNumber: 1), entry(second)])
        #expect(answer(command.action, pair).title?.contains("2") == true)
        let disk = FileEntry(url: here, name: "Disk", isDirectory: true, isPackage: false, isHidden: false, isSymlink: false,
                             isVolume: true, size: nil, modified: nil, created: nil, added: nil, kind: "", contentType: nil)
        var archive = pair, container = pair, server = pair, editing = pair, loading = pair, unavailable = pair
        archive.isInsideArchive = true
        container.isInContainerCopy = true
        server.isOnServer = true
        editing.isEditingText = true
        loading.isLoadingFolder = true
        unavailable.showsEditableFolder = false
        let trash = FakePane(selectedEntries: [entry(Trash.home.appending(path: "folder/note"), fileNumber: 2)])
        for invalid in [FakePane(), archive, container, server, editing, loading, unavailable, trash, unknown,
                        FakePane(selectedEntries: [disk]), FakePane(selectedEntries: [entry(here, fileNumber: 1), entry(URL(filePath: "/other/a.txt"), fileNumber: 2)])] {
            #expect(answer(command.action, invalid) == .init(isEnabled: false, title: command.title))
        }
    }

    @Test func onlySelectedAncestorsCoverDeeperRowsWhenGrouping() {
        let root = here.deletingLastPathComponent()
        let folder = entry(root.appending(path: "a"), fileNumber: 1)
        let child = entry(root.appending(path: "a/child"), fileNumber: 2)
        let next = entry(root.appending(path: "ab"), fileNumber: 3)
        let cousin = entry(root.appending(path: "ab/child"), fileNumber: 4)
        let nested = SiblingSelection.siblings(in: [child, next, folder, child, cousin])
        #expect(nested?.map(\.url) == [next.url, folder.url])
        #expect(SiblingSelection.siblings(in: [folder, cousin]) == nil)
        #expect(SiblingSelection.siblings(in: [child, cousin]) == nil)
        let other = entry(root.appending(path: "b/child"), fileNumber: 5)
        #expect(SiblingSelection.siblings(in: [child, other]) == nil)
        let command = StrataCommand.newFolderWithSelection
        let single = FakePane(selectedEntries: [child, folder, folder])
        #expect(answer(command.action, single).title == answer(command.action, FakePane(selectedEntries: [folder])).title)
        let roots = ["\u{212B}", "\u{00C5}"].map { root.appending(path: $0) }
        let first = entry(roots[0].appending(path: "a"), fileNumber: 5)
        let second = entry(roots[1].appending(path: "b"), fileNumber: 6)
        #expect(SiblingSelection.siblings(in: [first, second]) == nil)
        for url in [Trash.home, Trash.home.appending(path: "one/two")] {
            #expect(!answer(command.action, FakePane(selectedEntries: [entry(url, fileNumber: 7)])).isEnabled)
        }
    }

    private func answer(_ action: Selector, _ pane: FakePane) -> PaneCommandAvailability.Answer {
        PaneCommandAvailability.answer(for: action, represented: nil, in: pane)
    }

    private func entry(_ url: URL, fileNumber: UInt64? = nil) -> FileEntry {
        FileEntry(url: url, name: url.lastPathComponent, isDirectory: false, isPackage: false, isHidden: false, isSymlink: false,
                  isVolume: false, size: nil, modified: nil, created: nil, added: nil, kind: "", contentType: nil, fileNumber: fileNumber)
    }
}

@MainActor private struct FakePane: PaneCommandState {
    var isEditingText = false
    var isLoadingFolder = false
    var hasFolder = true
    var showsEditableFolder = true
    var isShowingResults = false
    var isShowingTrash = false
    var isAtBucketDirectory = false
    var isOnServer = false
    var canChangeServerSelection = true
    var canCreateOnServer = true
    var serverKind: RemoteServer.Kind?
    var isInsideArchive = false
    var isInContainerCopy = false
    var effectiveMode = BrowserViewMode.list
    var selectedEntries: [FileEntry] = []
    var selectedApps: [URL] = []
    var selectedArchives: [URL] = []
    var selectedContainers: [ContainerInfo] = []
    var clipboardHasFiles = false
    var canTagSelection = false
    var isStackContext = false
    var hasStackProjects = false
    var canOpenTerminalInContainer: Bool?
    var renameTitle = "Rename"
    var compressTitle = "Compress"
    var extractTitle = "Extract"
    var appUpdatesTitle = ""

    init(isShowingTrash: Bool = false, isInsideArchive: Bool = false, selectedEntries: [FileEntry] = [],
         clipboardHasFiles: Bool = false, canTagSelection: Bool = false) {
        self.isShowingTrash = isShowingTrash
        self.isInsideArchive = isInsideArchive
        self.selectedEntries = selectedEntries
        self.clipboardHasFiles = clipboardHasFiles
        self.canTagSelection = canTagSelection
    }

    func isBusy(_ container: ContainerInfo) -> Bool { false }
}
