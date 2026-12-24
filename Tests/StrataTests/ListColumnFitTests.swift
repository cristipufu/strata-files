import AppKit
import Testing
@testable import Strata
@testable import StrataModel

@MainActor struct ListColumnFitTests {
    let testEnvironment: IndependentEnvironment

    init() throws {
        testEnvironment = try IndependentEnvironment()
        testEnvironment.preferences.fitColumnWidths = true
    }

    private func list(_ tree: TestTree, width: CGFloat) async throws -> BrowserViewController {
        let browser = BrowserViewController(services: testEnvironment.services)
        browser.view.frame = NSRect(x: 0, y: 0, width: width, height: 500)
        browser.setMode(.list, remember: false)
        browser.load(tree.root)
        for _ in 0..<200 where !browser.isLoaded { try await Task.sleep(for: .milliseconds(20)) }
        try await settle(browser)
        return browser
    }

    private func settle(_ browser: BrowserViewController) async throws {
        for _ in 0..<5 {
            browser.view.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// The columns whose text is cut off in any row.
    private func truncated(_ browser: BrowserViewController) -> [String] {
        let outline = browser.outlineView
        return outline.tableColumns.enumerated().filter { !$1.isHidden && $1.identifier != .name }.flatMap { index, column in
            (0..<outline.numberOfRows).compactMap { row in
                guard let cell = outline.view(atColumn: index, row: row, makeIfNecessary: true) as? TextCellView,
                      let label = cell.textField else { return nil }
                let needed = label.intrinsicContentSize.width
                return needed > label.frame.width + 0.5
                    ? "\(column.identifier.rawValue) \(label.stringValue): \(needed) in \(label.frame.width), cell \(cell.frame.width), column \(column.width)" : nil
            }
        }
    }

    private func tree() throws -> TestTree {
        let tree = try TestTree("a.txt", "b.txt")
        let date = try #require(Calendar.current.date(from: DateComponents(year: 2025, month: 12, day: 23, hour: 22, minute: 48)))
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: tree.url("a.txt").path)
        return tree
    }

    @Test func columnsShowTheirLongestTextAndNameTakesTheRest() async throws {
        let browser = try await list(try tree(), width: 1000)
        #expect(browser.outlineView.numberOfRows == 2)
        #expect(truncated(browser) == [])
        let modified = try #require(browser.outlineView.tableColumn(withIdentifier: .modified))
        #expect(modified.width == browser.columnFit.width(for: modified))
        let shown = browser.outlineView.tableColumns.filter { !$0.isHidden }
        let used = shown.reduce(0) { $0 + $1.width } + browser.outlineView.intercellSpacing.width * CGFloat(shown.count + 1)
        #expect(abs(used - browser.outlineScrollView.contentView.bounds.width) <= 1)
    }

    @Test func columnsSqueezedInANarrowListGetTheirWidthBack() async throws {
        let browser = try await list(try tree(), width: 1000)
        let modified = try #require(browser.outlineView.tableColumn(withIdentifier: .modified))
        let fitted = modified.width
        browser.view.setFrameSize(NSSize(width: 380, height: 500))
        try await settle(browser)
        #expect(modified.width < fitted)
        browser.view.setFrameSize(NSSize(width: 1000, height: 500))
        try await settle(browser)
        #expect(modified.width == fitted)
        #expect(truncated(browser) == [])
    }

    @Test func withTheSettingOffWidthsStayUntilItIsTurnedOn() async throws {
        testEnvironment.preferences.fitColumnWidths = false
        let tree = try TestTree("folder/a.txt", "b.txt")
        let browser = try await list(tree, width: 1000)
        let kind = try #require(browser.outlineView.tableColumn(withIdentifier: .kind))
        kind.width = 83; browser.fitNameColumn()
        browser.load(tree.url("folder"))
        for _ in 0..<200 where !browser.isLoaded { try await Task.sleep(for: .milliseconds(20)) }
        try await settle(browser)
        #expect(kind.width == 83 && browser.columnFit.width(for: kind) == nil)

        _ = truncated(browser)  // Makes the row's cells, as on screen.
        try await settle(browser)
        #expect(kind.width == 83 && browser.columnFit.width(for: kind) == nil)
        testEnvironment.preferences.fitColumnWidths = true
        try await settle(browser)
        #expect(kind.width > 83 && kind.width == browser.columnFit.width(for: kind))
        #expect(truncated(browser) == [])

        let fitted = kind.width
        testEnvironment.preferences.fitColumnWidths = false
        try await settle(browser)
        #expect(kind.width == fitted)
    }

    @Test func aWidthSetByHandStaysUntilAnotherFolder() {
        var fit = ListColumnFit()
        let column = NSTableColumn(identifier: .modified)
        column.minWidth = 60
        #expect(fit.width(for: column) == nil)
        let grew = fit.show(200, in: .modified), narrower = fit.show(150, in: .modified)
        #expect(grew && !narrower && fit.width(for: column) == 200)
        _ = fit.show(5000, in: .modified)
        #expect(fit.width(for: column) == ListColumnFit.maximumWidth)
        fit.resizeByHand(.modified)
        #expect(fit.width(for: column) == nil)
        fit.reset()
        _ = fit.show(180, in: .modified)
        #expect(fit.width(for: column) == 180)
    }
}
