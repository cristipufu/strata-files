import AppKit
import Testing
@testable import Strata
@testable import StrataFiles

/// What a pane's context menu offers to change files, decided from where the selection is, with no window or disk.
struct BrowserContextMenuTests {
    private let here = URL(fileURLWithPath: "/strata-menu-fixture/a.txt")
    private let trash = Trash.home

    @Test func compressionOptionsAppearJustBelowCompress() throws {
        let local = actions([entry(here)])
        let immediate = try #require(local.firstIndex(of: StrataCommand.compress.action))
        #expect(local.firstIndex(of: StrataCommand.compressWithOptions.action) == immediate + 1)
    }

    @Test func anItemOnThisMacIsMovedToTheTrashAndOneInATrashIsPutBackOrDeleted() {
        let local = actions([entry(here)])
        #expect(local.contains(StrataCommand.moveToTrash.action))
        #expect(!local.contains(StrataCommand.putBack.action))
        #expect(!local.contains(StrataCommand.deleteImmediately.action))
        let trashed = actions([entry(trash.appending(path: "a.txt"))])
        #expect(Array(trashed.prefix(2)) == [StrataCommand.putBack.action, StrataCommand.deleteImmediately.action])
        #expect(trashed.contains(#selector(AppDelegate.emptyTrash(_:))))
        #expect(!trashed.contains(StrataCommand.moveToTrash.action))
        // Inside a trashed folder: already in the Trash, and not put back on its own.
        let inside = actions([entry(trash.appending(path: "f/a.txt"))])
        #expect(!inside.contains(StrataCommand.moveToTrash.action))
        #expect(!inside.contains(StrataCommand.putBack.action))
    }

    @Test func aServerOrAnArchiveIsOfferedOnlyWhatItCanDo() {
        // A server has no Trash: Delete… asks and deletes for good; nothing that would change it another way.
        var server = facts([entry(here)])
        server.isOnServer = true
        let onServer = actions(server)
        #expect(onServer.contains(StrataCommand.moveToTrash.action))
        #expect(onServer.contains(StrataCommand.getInfo.action))
        for command in [StrataCommand.cut, .duplicate, .compress, .compressWithOptions, .addToShelf] {
            #expect(!onServer.contains(command.action), "\(command.id)")
        }
        // An archive's or a container's copy is read-only: copying out, nothing that changes it.
        var archive = facts([entry(here)])
        archive.isInsideArchive = true
        let inArchive = actions(archive)
        #expect(inArchive.contains(StrataCommand.copy.action))
        #expect(inArchive.contains(StrataCommand.getInfo.action))
        for command in [StrataCommand.moveToTrash, .renameSelection, .cut, .duplicate, .compress, .compressWithOptions] {
            #expect(!inArchive.contains(command.action), "\(command.id)")
        }
    }

    @Test func aPackageOffersItsContentsAndAnArchiveOffersToBeOpenedAsAFolder() {
        let show = StrataCommand.showPackageContents.action, openAsFolder = #selector(BrowserViewController.openArchiveAsFolder(_:))
        let app = package("Tool.app")
        #expect(actions([app]).contains(show) && !actions([app]).contains(openAsFolder))
        let archive = entry(URL(fileURLWithPath: "/strata-menu-fixture/a.zip"))
        #expect(actions([archive]).contains(openAsFolder) && !actions([archive]).contains(show))
        // Whatever else is selected with it, and whatever isn't one: nothing to open into.
        #expect(!actions([app, entry(here)]).contains(show) && !actions([app, app]).contains(show))
        #expect(!actions([entry(here)]).contains(show) && !actions([entry(here)]).contains(openAsFolder))
        let folder = FileEntry(url: URL(fileURLWithPath: "/strata-menu-fixture/dir"), name: "dir", isDirectory: true, isPackage: false, isHidden: false,
                               isSymlink: false, isVolume: false, size: nil, modified: nil, created: nil, added: nil, kind: "", contentType: nil)
        #expect(!actions([folder]).contains(show) && !actions([folder]).contains(openAsFolder))
        // On a server a package is a plain folder: it opens like one.
        var server = facts([app])
        server.isOnServer = true
        #expect(!actions(server).contains(show))
    }

    @Test func newFolderInsideIsOfferedForOneFolderOnThisMacOnly() {
        let inside = #selector(BrowserViewController.newFolderInside(_:))
        let nature = folder("/strata-menu-fixture/Nature")
        #expect(actions([nature]).contains(inside))
        #expect(NewFolderInside.destination(in: [nature]) == nature.url)
        let link = FileEntry(url: URL(fileURLWithPath: "/strata-menu-fixture/link"), name: "link", isDirectory: true, isPackage: false, isHidden: false,
                             isSymlink: true, isVolume: false, size: nil, modified: nil, created: nil, added: nil, kind: "", contentType: nil)
        for selection in [[nature, folder("/strata-menu-fixture/Other")], [entry(here)], [package("Tool.app")], [link],
                          [folder(trash.appending(path: "Nature").path)], [folder(trash.appending(path: "f/Nature").path)]] {
            #expect(!actions(selection).contains(inside), "\(selection.map(\.name))")
            #expect(NewFolderInside.destination(in: selection) == nil)
        }
        var server = facts([nature])
        server.isOnServer = true
        var archive = facts([nature])
        archive.isInsideArchive = true
        var container = facts([nature])
        container.isInContainerCopy = true
        for elsewhere in [server, archive, container] { #expect(!actions(elsewhere).contains(inside)) }
    }

    @Test func aTypedFolderNameIsTrimmedAndRefusedWithFindersChecks() {
        #expect(BrowserRename.newName("  Red \n", refuse: { _ in Issue.record("Valid name refused") }) == "Red")
        for refused in ["", "   ", "a/b", "a/\u{301}b", ".hidden", ".\u{301}hidden"] {
            #expect(BrowserRename.newName(refused, refuse: { _ in }) == nil, "\(refused)")
        }
    }

    private func folder(_ path: String) -> FileEntry {
        let url = URL(fileURLWithPath: path)
        return FileEntry(url: url, name: url.lastPathComponent, isDirectory: true, isPackage: false, isHidden: false, isSymlink: false,
                         isVolume: false, size: nil, modified: nil, created: nil, added: nil, kind: "", contentType: nil)
    }

    @Test func dimmingIgnoredFilesIsACheckedPreferenceOnlyInARepository() throws {
        let command = StrataCommand.toggleDimIgnoredFiles
        var background = facts([])
        #expect(!actions(background).contains(command.action))
        background.isInRepository = true
        let environment = try IndependentEnvironment()
        let browser = BrowserViewController(services: environment.services)
        defer { browser.stopBackgroundWork(); withExtendedLifetime(environment) {} }
        let menu = BrowserContextMenu(facts: background, target: browser, openWithItem: { _ in NSMenuItem() }) { _ in }.make()
        let commands = menu.items.filter { $0.action == command.action }
        try #require(commands.count == 1)
        let item = try #require(commands.first)
        for enabled in [true, false, true] {
            environment.preferences.dimsIgnoredFiles = enabled
            menu.update()
            #expect(item.title == command.menuItem().title)
            #expect(item.state == (enabled ? .on : .off))
        }
    }

    private func package(_ name: String) -> FileEntry {
        FileEntry(url: URL(fileURLWithPath: "/strata-menu-fixture/\(name)"), name: name, isDirectory: true, isPackage: true, isHidden: false,
                  isSymlink: false, isVolume: false, size: nil, modified: nil, created: nil, added: nil, kind: "", contentType: nil)
    }

    private func actions(_ selection: [FileEntry]) -> [Selector?] {
        actions(facts(selection))
    }

    private func actions(_ facts: BrowserContextMenu.Facts) -> [Selector?] {
        BrowserContextMenu(facts: facts, target: NSObject(), openWithItem: { _ in NSMenuItem() }) { _ in }.make().items.map(\.action)
    }

    private func entry(_ url: URL) -> FileEntry {
        FileEntry(url: url, name: url.lastPathComponent, isDirectory: false, isPackage: false, isHidden: false, isSymlink: false,
                  isVolume: false, size: nil, modified: nil, created: nil, added: nil, kind: "", contentType: nil)
    }

    private func facts(_ selection: [FileEntry]) -> BrowserContextMenu.Facts {
        BrowserContextMenu.Facts(
            selection: selection, showsHiddenFiles: false, isOnServer: false, serverHasShell: false, isInsideArchive: false,
            isInContainerCopy: false, isShowingTrash: false, clipboardHasFiles: false, canOpenWith: false, canTag: false, renameTitle: "Rename",
            compressTitle: "Compress", extractTitle: "Extract", appUpdatesTitle: "", hasArchives: false, hasApps: false,
            containers: [], canDownload: false, canRemoveDownload: false, folderIsStack: false,
            folderIsEngine: false, folderIsArchiveCopy: false, selectionIsStacks: false, hasStackProjects: false, appliedTags: { [:] })
    }
}
