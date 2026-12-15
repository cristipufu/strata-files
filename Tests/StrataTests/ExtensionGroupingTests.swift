import AppKit
import Testing
@testable import Strata
@testable import StrataFiles
@testable import StrataModel
@testable import StrataSupport

@MainActor struct ExtensionGroupingTests {
    private func browser(_ env: IndependentEnvironment) -> BrowserViewController {
        let browser = BrowserViewController(services: env.services)
        browser.view.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        return browser
    }

    private func rows(_ browser: BrowserViewController) throws -> [String] {
        let outline = browser.outlineView
        return try (0..<outline.numberOfRows).map { row in
            let item = try #require(outline.item(atRow: row))
            if let node = item as? FileNode { return node.entry.name }
            #expect(browser.outlineView(outline, isGroupItem: item))
            #expect(!browser.outlineView(outline, shouldSelectItem: item))
            #expect(browser.outlineView(outline, pasteboardWriterForItem: item) == nil)
            let heading = try #require(outline.view(atColumn: 0, row: row, makeIfNecessary: true) as? NSTextField)
            return heading.stringValue
        }
    }

    @Test func cameraPairsKeepTheirSelectionFilterAndSortWhenSwitchingGroups() async throws {
        let tree = try TestTree("IMG_01.ARW", "IMG_01.JPG", "IMG_02.arw", "IMG_02.jpg", "skip.txt")
        let before = tree.snapshot()
        let env = try IndependentEnvironment(), browser = browser(env)
        defer { browser.stopBackgroundWork(); withExtendedLifetime(env) {} }
        browser.load(tree.root)
        await browser.directoryReads.task?.value
        let grouping = try #require(FolderGrouping(rawValue: "extension"))
        let menu = StrataCommand.groupBy(grouping).menuItem()
        let kind = StrataCommand.groupBy(.kind).menuItem()
        #expect(menu.identifier?.rawValue == "groupBy.extension")
        #expect(browser.validateMenuItem(menu) && menu.state == .off)
        browser.groupBy(kind)
        browser.setFilter("IMG")
        let raws = [tree.url("IMG_01.ARW"), tree.url("IMG_02.arw")]
        browser.select(raws)
        browser.groupBy(menu)
        #expect(browser.validateMenuItem(menu) && menu.state == .on)
        #expect(browser.validateMenuItem(kind) && kind.state == .off)
        #expect(browser.filter == "IMG")
        #expect(Set(browser.selectedURLs) == Set(raws))
        #expect(try rows(browser) == ["ARW", "IMG_01.ARW", "IMG_02.arw", "JPG", "IMG_01.JPG", "IMG_02.jpg"])
        browser.copyPath(nil)
        let paths = env.services.clipboard.pasteboard.string(forType: .string)?.components(separatedBy: "\n")
        #expect(paths == raws.map(\.path))
        browser.setFilter("")
        browser.applySort(.name, ascending: false)
        browser.select(raws)
        browser.refresh()
        await browser.directoryReads.task?.value
        #expect(try rows(browser) == ["ARW", "IMG_02.arw", "IMG_01.ARW", "JPG", "IMG_02.jpg", "IMG_01.JPG", "TXT", "skip.txt"])
        #expect(Set(browser.selectedURLs) == Set(raws))
        browser.groupBy(kind)
        #expect(browser.validateMenuItem(kind) && kind.state == .on)
        #expect(Set(browser.selectedURLs) == Set(raws))
        #expect(try !rows(browser).contains("ARW"))
        browser.groupBy(StrataCommand.groupBy(.none).menuItem())
        #expect(try rows(browser).count == before.count)
        #expect(tree.snapshot() == before)
    }

    @Test func aHeadingKeepsItsIdentityWhileItsMembersChangeAndLeavesWithTheLastMember() throws {
        let tree = try TestTree("first.ARW", "second.arw", "other.JPG")
        let nodes = try ["first.ARW", "second.arw", "other.JPG"].map {
            FileNode(entry: try #require(FileEntry(url: tree.url($0))))
        }
        let sections = ListSections()
        sections.update(nodes, grouping: .fileExtension)
        let heading = try #require(sections.roots?.first as? ListGroupHeading)
        let key = try #require(sections.viewportKey(heading))
        sections.update(Array(nodes.dropFirst()), grouping: .fileExtension)
        #expect(sections.heading(for: key) === heading)
        sections.update([nodes[2]], grouping: .fileExtension)
        #expect(sections.heading(for: key) == nil)
        #expect(sections.heading(for: nodes[2].entry.fileViewKey) == nil)
        sections.update(nodes, grouping: .none)
        #expect(sections.roots == nil)
        #expect(tree.snapshot() == ["first.ARW", "other.JPG", "second.arw"])
    }

    @Test func manyExtensionsKeepDistinctFilesRowsAndGridPositions() throws {
        let root = URL(filePath: "/fixture", directoryHint: .isDirectory)
        let files = (0..<2_048).map { index in
            let name = "part." + String(index)
            return FileEntry(url: root.appending(path: name, directoryHint: .notDirectory), name: name,
                isDirectory: false, isPackage: false, isHidden: false, isSymlink: false, isVolume: false,
                size: nil, modified: nil, created: nil, added: nil, kind: "", contentType: nil)
        }
        let grouped = FileSections(files, grouping: .fileExtension)
        try #require(grouped.sections.count == files.count && grouped.rowCount == 2 * files.count)
        var rows: [FilePathKey: Int] = [:]
        grouped.indexTableRows(into: &rows)
        #expect(rows.count == grouped.rowCount)
        for (index, entry) in grouped.entries.enumerated() {
            let path = IndexPath(item: 0, section: index), row = index * 2
            guard grouped.path(for: index) == path, grouped.index(at: path) == index,
                  let heading = grouped.heading(atRow: row), heading.title == entry.url.pathExtension,
                  rows[heading.viewportKey] == row, grouped.entry(atRow: row) == nil,
                  rows[entry.fileViewKey] == row + 1, grouped.entry(atRow: row + 1)?.url == entry.url,
                  grouped.heading(atRow: row + 1) == nil else {
                Issue.record("Wrong section or file for \(entry.name) at index \(index)")
                return
            }
        }
        #expect(grouped.index(at: IndexPath(item: 1, section: 0)) == nil)
        #expect(grouped.index(at: IndexPath(item: 0, section: files.count)) == nil)
        #expect(grouped.index(at: IndexPath()) == nil)
        for index in [-1, Int.min, Int.max, grouped.rowCount] {
            #expect(grouped.path(for: index) == nil)
            #expect(grouped.entry(atRow: index) == nil)
            #expect(grouped.heading(atRow: index) == nil)
        }

        let layout = GridLayout()
        layout.sections = grouped.sections
        let last = files.count - 1
        for index in [0, 1, last / 2, last - 1, last] {
            let frame = layout.frame(for: index)
            #expect(layout.index(at: NSPoint(x: frame.midX, y: frame.midY)) == index)
            #expect(layout.indexes(in: frame) == index..<(index + 1))
            #expect(layout.verticalNeighbor(of: index, down: false) == max(index - 1, 0))
            #expect(layout.verticalNeighbor(of: index, down: true) == min(index + 1, last))
            let paths = layout.layoutAttributesForElements(in: frame).filter { $0.representedElementKind == nil }.compactMap(\.indexPath)
            #expect(paths == [IndexPath(item: 0, section: index)])
        }
        #expect(layout.indexes(in: .infinite) == files.indices)
        #expect(layout.frame(for: files.count) == .zero)
    }

    @Test func storedNamesDecideTheGroupEvenWhenExtensionsAreHidden() async throws {
        let tree = try TestTree("Folder.jpg/inside.png", "Tool.app/", ".env", ".config.json", "archive.tar.gz", "README", "trailing.")
        let before = tree.snapshot()
        let env = try IndependentEnvironment(), browser = browser(env)
        defer { browser.stopBackgroundWork(); withExtendedLifetime(env) {} }
        env.preferences.showHidden = true
        env.preferences.showListNameExtensions = false
        browser.load(tree.root)
        await browser.directoryReads.task?.value
        browser.groupBy(StrataCommand.groupBy(.fileExtension).menuItem())
        let displayed = try rows(browser)
        let noExtension = String(localized: "No Extension")
        #expect(Array(displayed.prefix(9)) == [FileKindGroup.folders.title, "Folder.jpg", "APP", "Tool.app", "GZ", "archive.tar.gz",
                                              "JSON", ".config.json", noExtension])
        #expect(Set(displayed.dropFirst(9)) == [".env", "README", "trailing."])
        #expect(tree.snapshot() == before)
    }
}
