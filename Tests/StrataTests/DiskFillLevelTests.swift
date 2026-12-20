import AppKit
import Testing
@testable import Strata

@Suite struct DiskFillLevelTests {
    @Test(arguments: [(0.0, DiskFillLevel.normal), (0.799, .normal), (0.8, .warning), (0.899, .warning),
                      (0.9, .critical), (1.0, .critical)])
    func levelChangesAtItsThresholds(fraction: Double, level: DiskFillLevel) {
        #expect(DiskFillLevel(fraction: fraction) == level)
    }

    @Test func eachLevelHasItsSystemColor() {
        #expect(DiskFillLevel.normal.color == .systemBlue)
        #expect(DiskFillLevel.warning.color == .systemYellow)
        #expect(DiskFillLevel.critical.color == .systemRed)
    }

    @Test func fractionIsTheUsedShareOfTheTotal() {
        #expect(VolumeSpace(free: 250, total: 1000).usedFraction == 0.75)
        #expect(VolumeSpace(free: 0, total: 1000).usedFraction == 1)
        #expect(VolumeSpace(free: 1000, total: 1000).usedFraction == 0)
    }

    @Test(arguments: [nil, 0, -1] as [Int64?])
    func thereIsNoFractionWithoutATotal(total: Int64?) {
        #expect(VolumeSpace(free: 100, total: total).usedFraction == nil)
    }

    @Test func moreFreeThanTotalCountsAsEmpty() {
        #expect(VolumeSpace(free: 2000, total: 1000).usedFraction == 0)
    }

    @Test(arguments: [(NSTableView.RowSizeStyle.small, CGFloat(24)), (.medium, 28), (.large, 32)])
    func barSitsUnderTheNameAndTheIconStaysWithIt(size: NSTableView.RowSizeStyle, height: CGFloat) throws {
        let cell = SidebarCellView(frame: NSRect(x: 0, y: 0, width: 180, height: height))
        cell.rowSizeStyle = size
        cell.configure(title: "Backup", symbol: "externaldrive", ejection: .init(isUnderway: { false }, perform: {}))
        cell.showFreeSpace(VolumeSpace(free: 250, total: 1000))
        cell.layoutSubtreeIfNeeded()
        let fields = cell.subviews.compactMap { $0 as? NSTextField }
        let name = try #require(fields.first { $0.stringValue == "Backup" })
        let free = try #require(fields.first { $0 !== name })
        let icon = try #require(cell.subviews.compactMap { $0 as? NSImageView }.first)
        let bar = try #require(cell.subviews.compactMap { $0 as? DiskUsageBar }.first)
        func frame(_ view: NSView) -> NSRect { view.alignmentRect(forFrame: view.frame) }
        #expect(!bar.isHidden && !bar.isAccessibilityElement())
        #expect(bar.frame.height == 3)
        #expect(bar.frame.minX == frame(name).minX && bar.frame.maxX == frame(free).maxX)
        #expect(bar.frame.maxY <= name.frame.minY)
        #expect(bar.frame.minY >= 0 && name.frame.maxY <= height)
        #expect(name.frame.midY > cell.bounds.midY)
        #expect(abs(frame(icon).midY - frame(name).midY) <= 0.5)
    }

    @Test(arguments: [VolumeSpace(free: 100), VolumeSpace(free: 100, total: 0), nil])
    func rowsWithoutATotalHaveNoBarAndACenteredName(space: VolumeSpace?) throws {
        let cell = SidebarCellView(frame: NSRect(x: 0, y: 0, width: 180, height: 28))
        cell.configure(title: "NAS", symbol: "externaldrive")
        cell.showFreeSpace(VolumeSpace(free: 250, total: 1000))
        cell.showFreeSpace(space)
        cell.layoutSubtreeIfNeeded()
        let name = try #require(cell.subviews.compactMap { $0 as? NSTextField }.first { $0.stringValue == "NAS" })
        let bar = try #require(cell.subviews.compactMap { $0 as? DiskUsageBar }.first)
        #expect(bar.isHidden)
        #expect(abs(name.frame.midY - cell.bounds.midY) <= 0.5)
    }

    @Test func anEmptyDiskStillShowsAOnePointFill() throws {
        let bar = DiskUsageBar(frame: NSRect(x: 0, y: 0, width: 100, height: 3))
        bar.fraction = 0
        let bitmap = try #require(bar.bitmapImageRepForCachingDisplay(in: bar.bounds))
        bar.cacheDisplay(in: bar.bounds, to: bitmap)
        let y = bitmap.pixelsHigh / 2
        let fill = try #require(bitmap.colorAt(x: 0, y: y)), track = try #require(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: y))
        #expect(fill.alphaComponent > track.alphaComponent)
    }
}
