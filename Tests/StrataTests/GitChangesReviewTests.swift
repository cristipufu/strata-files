import AppKit
import Testing
@testable import Strata
@testable import StrataDev
@testable import StrataModel

extension GitChangesTests {
    nonisolated private func entry(_ path: String, directory: Bool = false, deleted: Bool = false) -> GitPathStatus {
        GitPathStatus(path: path, kind: deleted ? .tracked : .untracked, index: .unmodified,
                      worktree: deleted ? .deleted : .unmodified, originalPath: nil, isSubmodule: false, isDirectory: directory)
    }

    @Test func compressedTreeKeepsScopedPathsDeletionsAndNamesThatChangeType() async throws {
        let deleted = entry("src/old", deleted: true)
        let child = entry("src/old/lib/core/nested.swift")
        let tree = await GitChangesTree.build([deleted, child, entry("src2/other"), entry("src/root.swift")],
                                              below: "src", selecting: child.path)
        #expect(tree.roots.map(\.title) == ["old/lib/core", "old", "root.swift"])
        #expect(tree.files.count == 3 && tree.firstFile?.path == child.path)
        let parent = try #require(tree.ancestors(of: child.path).first)
        #expect(tree.children(of: parent).map(\.path) == [child.path])
        #expect(tree.ancestors(of: deleted.path).isEmpty)
    }

    @MainActor @Test func disclosureCancelsOnlyHiddenReadsAndKeepsTheReviewedFile() async throws {
        let disk = try TestTree("Atlas/chosen", "Atlas/src/new/file", "Atlas/src/other")
        try await git(["init", "-q"], in: disk.url("Atlas"))
        let snapshot = await status(disk)
        let chosen = entry("chosen"), deferred = entry("src/new", directory: true)
        let removed = entry("src/new/gone", deleted: true)
        let tree = await GitChangesTree.build([chosen, deferred, removed, entry("src/other")], below: "", selecting: chosen.path)
        let gate = PreviewReadGate<GitFileChanges.FolderContents>()
        actor Listing {
            var first = true
            func read(_ entry: GitPathStatus, snapshot: GitStatusSnapshot,
                      holding gate: PreviewReadGate<GitFileChanges.FolderContents>) async -> GitFileChanges.FolderContents {
                if first {
                    first = false
                    return (try? await gate.read()) ?? .unavailable
                }
                return await GitFileChanges.untrackedFiles(in: entry, snapshot: snapshot)
            }
        }
        let listing = Listing()
        let sidebar = GitChangesSidebar(snapshot: snapshot) { await listing.read($0, snapshot: $1, holding: gate) }
        var visits: [String] = []
        sidebar.onFile = { visits.append($0.path) }
        sidebar.install(tree)
        let parent = try #require(tree.folder(at: "src")), child = try #require(tree.folder(at: deferred.path))
        sidebar.outline.expandItem(parent)
        #expect(sidebar.requests.isEmpty)
        sidebar.outline.expandItem(child)
        let old = try #require(sidebar.requests[child.path])
        await gate.waitUntilStarted()
        sidebar.outline.collapseItem(parent)
        #expect(old.isCancelled && sidebar.requests.isEmpty)
        sidebar.outline.expandItem(parent)
        sidebar.outline.expandItem(child)
        let next = try #require(sidebar.requests[child.path])
        await next.value
        gate.finish(.success(.files([entry("src/new/stale")])))
        await old.value
        let paths = (0..<sidebar.outline.numberOfRows).compactMap { (sidebar.outline.item(atRow: $0) as? GitChangesTree.Node)?.path }
        #expect(paths.contains("src/new/file") && paths.contains(removed.path) && !paths.contains("src/new/stale"))
        sidebar.outline.collapseItem(child)
        sidebar.outline.expandItem(child)
        #expect(sidebar.requests.isEmpty && visits == [chosen.path])
    }

    @MainActor @Test func wrappedRowsPreserveSourceTextSelectionAndCancelOnReplacement() async throws {
        let original = "\t" + String(repeating: "資料👩🏽‍💻 word ", count: 15) + "\u{202E}end"
        let diff = try patch(GitPatch.addedFile(Data((original + "\n\n").utf8)))
        let wrapping = try #require(await GitPatchWrapping.layout(diff, width: 130, fontName: "Menlo", size: 12))
        let fragments = wrapping.rows.filter { $0.line == 1 }
        #expect(fragments.count > 2)
        #expect(fragments.map(\.text).joined() == diff.lines[1].displayText)
        #expect(diff.lines[1].displayText.hasSuffix(#"\u{202E}end"#))
        #expect(wrapping.rows.last?.text == "")
        #expect(GitDiffText.visible("a\tb\nc") == #"a\tb\u{A}c"#)

        let view = GitPatchView(frame: NSRect(x: 0, y: 0, width: 410, height: 145))
        view.show(.patch(diff))
        view.layoutSubtreeIfNeeded()
        let scroll = try #require(view.subviews.compactMap { $0 as? NSScrollView }.first)
        let table = try #require(scroll.documentView as? NSTableView)
        table.selectRowIndexes([1], byExtendingSelection: false)
        view.setWrapping(true)
        view.layoutSubtreeIfNeeded()
        await view.wrapRequest?.value
        let narrowCount = table.numberOfRows
        #expect(narrowCount > diff.lines.count && table.selectedRowIndexes.count > 1)
        #expect(view.selectedText() == original && !scroll.hasHorizontalScroller)
        let continuation = try #require(table.selectedRowIndexes.last)
        table.selectRowIndexes([continuation], byExtendingSelection: false)
        #expect(view.selectedText() == original)
        view.frame.size.width = 800
        view.needsLayout = true
        view.layoutSubtreeIfNeeded()
        await view.wrapRequest?.value
        #expect(table.numberOfRows < narrowCount && view.selectedText() == original)
        view.setWrapping(false)
        #expect(table.selectedRowIndexes == [1] && table.numberOfRows == diff.lines.count)
        view.setWrapping(true)
        view.layoutSubtreeIfNeeded()
        let pending = try #require(view.wrapRequest)
        view.show(.binary)
        await pending.value
        #expect(pending.isCancelled && table.numberOfRows == 0 && view.selectedText() == nil)
    }

    @MainActor @Test func reviewWindowHasStandardControlsAndOwnsItsLifetime() async throws {
        let disk = try TestTree("Atlas/one", "Atlas/two")
        try await git(["init", "-q"], in: disk.url("Atlas"))
        let snapshot = await status(disk)
        let store = GitStatusStore(isEnabled: true)
        let services = try IndependentEnvironment(git: store).services
        let browser = BrowserWindowController(location: disk.url("Atlas"), services: services)
        let registry = services.gitChanges
        let window = try #require(registry.open(snapshot, folder: "", filter: .all, initial: snapshot.entries["one"]))
        defer { window.close() }
        for button: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
            #expect(window.standardWindowButton(button) != nil)
        }
        #expect(window.styleMask.contains(.resizable) && window.collectionBehavior.contains(.fullScreenPrimary))
        window.setContentSize(NSSize(width: 825, height: 430))
        let frame = window.frame
        browser.window?.close()
        #expect(registry.count == 1 && window.sheetParent == nil)
        let again = registry.open(snapshot, folder: "", filter: .all, initial: snapshot.entries["two"])
        #expect(again === window && again?.frame == frame && registry.count == 1)
        await (window.contentViewController as? GitChangesController)?.listing?.value
        weak var released: GitChangesController?
        try autoreleasepool {
            let viewer = try #require(window.contentViewController as? GitChangesController)
            released = viewer
            #expect(viewer.current?.path == "two")
            let toggle = try #require(controls(NSButton.self, in: viewer.view).first { $0.identifier?.rawValue == "gitDiff.wrapLines" })
            #expect(toggle.state == .off)
            services.preferences.gitDiffWrapLines = true
            #expect(toggle.state == .on)
            store.isEnabled = false
        }
        #expect(registry.count == 0 && window.contentViewController == nil)
        await Task.yield()
        #expect(released == nil)
        #expect(registry.open(snapshot, folder: "", filter: .all) == nil)
    }

    @MainActor @Test func sidebarDividerAndScrollbarExposeLongPathsWithoutChangingTheReview() async throws {
        let path = "Sources/Library/" + String(repeating: "VeryLongName", count: 5) + "資料.swift"
        let disk = try TestTree("Atlas/" + path, "Atlas/keep.txt")
        let root = disk.url("Atlas")
        try await git(["init", "-q"], in: root)
        try await git(["add", "."], in: root)
        try await git(["commit", "-qm", "base"], in: root)
        try write("modified", to: path, in: disk)
        try write("modified", to: "keep.txt", in: disk)
        let snapshot = await status(disk)
        let services = try IndependentEnvironment(git: GitStatusStore(isEnabled: true)).services
        let window = try #require(services.gitChanges.open(snapshot, folder: "", filter: .all, initial: snapshot.entries[path]))
        defer { window.close() }
        let viewer = try #require(window.contentViewController as? GitChangesController)
        await viewer.listing?.value
        await viewer.request?.value
        let split = try #require(controls(NSSplitView.self, in: viewer.view).first)
        let outline = try #require(controls(NSOutlineView.self, in: split).first)
        let scroll = try #require(outline.enclosingScrollView)
        let thumb = try #require(scroll.horizontalScroller)
        viewer.view.layoutSubtreeIfNeeded()
        let sidebar = try #require(split.arrangedSubviews.first)
        let initialWidth = sidebar.frame.width
        #expect(abs(initialWidth - 225) < 2)
        split.setPosition(initialWidth + 100, ofDividerAt: 0)
        viewer.view.layoutSubtreeIfNeeded()
        #expect(abs(sidebar.frame.width - initialWidth - 100) < 2)
        #expect(scroll.scrollerStyle == .legacy && !thumb.isHidden && thumb.knobProportion < 1)
        let right = outline.frame.width - scroll.contentSize.width
        #expect(right > 100)
        scroll.contentView.scroll(to: NSPoint(x: right, y: 0))
        scroll.reflectScrolledClipView(scroll.contentView)
        #expect(abs(scroll.documentVisibleRect.maxX - outline.frame.maxX) < 2)
        let row = outline.selectedRow
        let cell = try #require(outline.view(atColumn: 0, row: row, makeIfNecessary: true) as? NSTableCellView)
        let name = try #require(cell.textField)
        #expect(name.bounds.width >= name.intrinsicContentSize.width - 1)
        services.preferences.gitDiffWrapLines = true
        #expect(viewer.current?.path == path && scroll.hasHorizontalScroller)
        let folder = try #require(outline.item(atRow: 0) as? GitChangesTree.Node)
        outline.collapseItem(folder)
        viewer.view.layoutSubtreeIfNeeded()
        #expect(outline.frame.width <= scroll.contentSize.width + 1 && (scroll.horizontalScroller?.isHidden != false || !scroll.hasHorizontalScroller))
        #expect(scroll.documentVisibleRect.minX == 0 && viewer.current?.path == path)
        outline.expandItem(folder)
        viewer.view.layoutSubtreeIfNeeded()
        #expect(scroll.hasHorizontalScroller && scroll.horizontalScroller?.isHidden == false && (scroll.horizontalScroller?.knobProportion ?? 1) < 1)
        let expandedWidth = outline.frame.width
        split.setPosition(expandedWidth + 30, ofDividerAt: 0)
        viewer.view.layoutSubtreeIfNeeded()
        #expect(sidebar.frame.width > expandedWidth && (scroll.horizontalScroller?.isHidden != false || !scroll.hasHorizontalScroller))
    }

    @Test func hugeLockfilesShowSmallChangesAndBoundRewrites() async throws {
        let disk = try TestTree("Atlas/Cargo.lock", "Atlas/uv.lock")
        let root = disk.url("Atlas")
        try await git(["init", "-q"], in: root)
        let checksum = String(repeating: "a", count: 64)
        let baseline = (0..<32_000).map { "package-\($0) = \"v1-\(checksum)\"\n" }.joined()
        try #require(baseline.utf8.count > 2 * GitPatch.byteLimit)
        for name in ["Cargo.lock", "uv.lock"] { try write(baseline, to: name, in: disk) }
        try await git(["add", "."], in: root)
        try await git(["commit", "-qm", "lockfiles"], in: root)
        try write(baseline.replacingOccurrences(of: "package-12900 = \"v1", with: "package-12900 = \"v2"), to: "Cargo.lock", in: disk)
        try write(baseline.replacingOccurrences(of: "v1-", with: "v2-"), to: "uv.lock", in: disk)
        let snapshot = await status(disk)
        let small = try #require(snapshot.entries["Cargo.lock"]), large = try #require(snapshot.entries["uv.lock"])
        let change = try patch(await GitFileChanges.read(small, in: snapshot, version: .all))
        #expect(change.additions == 1 && change.deletions == 1)
        #expect(change.lines.contains { $0.new == 12_901 && $0.kind == .added })
        if case .tooLarge = await GitFileChanges.read(large, in: snapshot, version: .all) {} else { Issue.record("Huge rewrite was rendered") }
        if case .tooLarge = GitPatch.addedFile(Data(String(repeating: "x\n", count: 10_000).utf8)) {} else { Issue.record("Oversized added-file patch was accepted") }
    }
}
