import AppKit
import Testing
@testable import Strata
@testable import StrataFiles

struct SelectedFileComparisonTests {
    @Test func comparesExactBytesAndAlignsTextChangesInSelectionOrder() async throws {
        let tree = try TestTree("left", "right")
        let left = tree.url("left"), right = tree.url("right")
        for (old, new) in [("", ""), ("same\n", "same\n")] {
            try Data(old.utf8).write(to: left)
            try Data(new.utf8).write(to: right)
            guard case .identical = try await SelectedFileComparison.compare(left: left, right: right)
            else { Issue.record("Identical bytes reported as changed"); continue }
        }
        try Data("keep\nold\ntail\n".utf8).write(to: left)
        try Data("keep\nnew\nmore\ntail\n".utf8).write(to: right)
        guard case .text(let diff) = try await SelectedFileComparison.compare(left: left, right: right)
        else { Issue.record("Expected a text diff"); return }
        let columns = LineDiff.Columns(diff.rows)
        #expect(diff.added == 2 && diff.removed == 1)
        #expect(columns.changes == [1])
        #expect(columns.pairs.map { $0.left?.text } == ["keep", "old", nil, "tail"])
        #expect(columns.pairs.map { $0.right?.text } == ["keep", "new", "more", "tail"])
        for (a, b) in [(Data("same".utf8), Data("same\n".utf8)), (Data([0, 0xff]), Data([0, 0xfe])),
                       (Data(repeating: 3, count: 1_300_000), Data(repeating: 4, count: 1_300_000))] {
            try a.write(to: left)
            try b.write(to: right)
            guard case .different = try await SelectedFileComparison.compare(left: left, right: right)
            else { Issue.record("Distinct bytes must not compare equal"); continue }
        }
    }

    @Test func refusesLinksSameFileMissingSourcesAndPrecancelledRequests() async throws {
        let tree = try TestTree("file", "other")
        let file = tree.url("file"), other = tree.url("other"), link = tree.url("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: other)
        for url in [link, file, tree.root, tree.url("missing")] {
            await #expect(throws: (any Error).self) { try await SelectedFileComparison.compare(left: file, right: url) }
        }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await SelectedFileComparison.compare(left: file, right: other)
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func externalToolsReceiveTwoLiteralPathsAndReportLaunchFailures() async throws {
        let tree = try TestTree("two words", "引用 ' quote")
        let left = tree.url("two words"), right = tree.url("引用 ' quote")
        let tool = try FileComparisonTool(template: "open -a 'Beyond Compare' {left} {right}", left: left, right: right)
        #expect(tool.arguments == ["-a", "Beyond Compare", left.path, right.path])
        for bad in ["{left} {right}", "diff {left}", "diff '{left} {right}", "diff {left}{right}"] {
            #expect(throws: FileComparisonTool.Failure.self) { try FileComparisonTool(template: bad, left: left, right: right) }
        }
        try Data("old".utf8).write(to: left)
        try Data("new".utf8).write(to: right)
        let actual = try FileComparisonTool(template: "/usr/bin/diff -u {left} {right}", left: left, right: right)
        let output = try await actual.run()
        #expect(output.contains("-old") && output.contains("+new"))
        let missing = try FileComparisonTool(template: "missing-strata-test-tool {left} {right}", left: left, right: right)
        await #expect(throws: FileComparisonTool.Failure.self) { try await missing.run() }
    }

    @Test func bothPanesSupplyOneLocalSelectionAndContextCommandsRevalidateIt() async throws {
        let tree = try TestTree("left/a", "left/extra", "right/b", "right/folder/")
        let env = try PreviewEnvironment(tree, windows: .headless)
        let window = BrowserWindowController(location: tree.url("left"), secondPane: tree.url("right"), services: env.services)
        defer { window.window?.close() }
        let left = window.panes[0].browser, right = window.panes[1].browser
        await left.directoryReads.task?.value
        await right.directoryReads.task?.value
        left.select([tree.url("left/a")])
        right.select([tree.url("right/b")])
        let menu = StrataCommand.compareSelectedFiles.menuItem()
        #expect(window.validateMenuItem(menu))
        let pair = try #require(SelectedFilePair(panes: window.panes))
        let sheet = SelectedFilesController(pair: pair, preferences: env.services.preferences)
        _ = sheet.view
        sheet.viewWillAppear()
        await sheet.request?.value
        sheet.view.setFrameSize(sheet.preferredContentSize)
        sheet.view.layoutSubtreeIfNeeded()
        try checkComparisonRowLayout(in: sheet)
        let gate = PreviewReadGate<SelectedFileComparison.Outcome>()
        let retiring = SelectedFilesController(pair: pair, preferences: env.services.preferences) { _, _ in try await gate.read() }
        _ = retiring.view
        retiring.viewWillAppear()
        await gate.waitUntilStarted()
        let pending = try #require(retiring.request)
        retiring.viewDidDisappear()
        gate.finish(.success(.identical))
        await pending.value
        #expect(pending.isCancelled && retiring.request == nil)

        let captured = try #require(left.makeContextMenu().items.first { $0.action == menu.action })
        let palette = try #require(window.paletteCommand(.compareSelectedFiles))
        left.select([tree.url("left/extra")])
        palette.run()
        #expect(window.window?.attachedSheet == nil)
        window.compareSelectedFiles(captured)
        #expect(window.window?.attachedSheet == nil)
        right.select([tree.url("right/folder")])
        #expect(!window.validateMenuItem(menu))
        right.select([tree.url("right/b")])
        left.select([tree.url("left/a"), tree.url("left/extra")])
        #expect(!window.validateMenuItem(menu))
    }

    private func checkComparisonRowLayout(in sheet: SelectedFilesController) throws {
        let stack = try #require(sheet.view as? NSStackView)
        let tables = stack.arrangedSubviews.compactMap { ($0 as? NSScrollView)?.documentView as? NSTableView }
        let table = try #require(tables.first)
        let row = table.rect(ofRow: 0)
        for column in table.tableColumns.indices {
            let cell = try #require(table.view(atColumn: column, row: 0, makeIfNecessary: true) as? NSTableCellView)
            cell.layoutSubtreeIfNeeded()
            let source = try #require(cell.textField)
            let text = source.convert(source.bounds, to: table)
            #expect(abs(text.midY - row.midY) <= 1)
            #expect(row.height >= text.height)
            #expect(row.height + table.intercellSpacing.height <= text.height + 4)
        }
    }

    @Test func reusedDiffCellsKeepCodeAlignedAndClearMissingLines() throws {
        let left = (1...10).map(String.init).joined(separator: "\n")
        let right = left + "\nextra"
        let diff = try #require(LineDiff.compute(old: left, new: right))
        let rows = LineDiff.Columns(diff.rows).pairs
        let cell = FileComparisonCell(frame: NSRect(x: 0, y: 0, width: 320, height: FileComparisonCell.rowHeight))
        let source = try #require(cell.textField)
        var origins: [CGFloat] = []
        for row in rows {
            cell.show(row, isLeft: false)
            cell.layoutSubtreeIfNeeded()
            origins.append(source.frame.minX)
        }
        #expect(Set(origins).count == 1)
        #expect(source.stringValue == "extra")
        let added = try #require(rows.last)
        cell.show(added, isLeft: true)
        #expect(cell.subviews.compactMap { $0 as? NSTextField }.allSatisfy { $0.stringValue.isEmpty })
        let gap = try #require(rows.first { $0.gap != nil })
        cell.show(gap, isLeft: true)
        #expect(!source.stringValue.isEmpty)
        #expect(cell.subviews.compactMap { $0 as? NSTextField }.filter { !$0.stringValue.isEmpty }.count == 1)
    }
}
