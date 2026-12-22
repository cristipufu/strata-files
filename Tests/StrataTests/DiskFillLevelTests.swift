import AppKit
import Testing
@testable import Strata
@testable import StrataSupport

@Suite struct DiskFillLevelTests {
    @Test func fractionIsTheUsedShareOfTheTotal() {
        #expect(VolumeSpace(free: 250, total: 1000).usage?.fraction == 0.75)
        #expect(VolumeSpace(free: 0, total: 1000).usage?.fraction == 1)
        #expect(VolumeSpace(free: 1000, total: 1000).usage?.fraction == 0)
        #expect(VolumeSpace(free: .min, total: .max).usage?.fraction == 1)
    }

    @Test(arguments: [nil, 0, -1, 50] as [Int64?])
    func thereIsNoFractionWithoutAConsistentTotal(total: Int64?) {
        #expect(VolumeSpace(free: 100, total: total).usage == nil)
    }

    @Test func accessibleHelpDistinguishesEquallyFreeDisksAndKeepsTheOriginalHelp() throws {
        let cell = SidebarCellView(frame: NSRect(x: 0, y: 0, width: 180, height: 28))
        cell.configure(title: "Backup", symbol: "externaldrive", help: "Drive help")
        let free: Int64 = 10_000_000_000
        let bar = try #require(cell.subviews.compactMap { $0 as? DiskUsageBar }.first)
        for (total, fraction) in [(2 * free, 0.5), (20 * free, 0.95)] {
            cell.showFreeSpace(VolumeSpace(free: free, total: total))
            let help = try #require(cell.accessibilityHelp())
            #expect(help == cell.toolTip && help.contains("Drive help"))
            #expect(help.contains(Format.bytes(free)) && help.contains(Format.bytes(total)))
            #expect(help.contains(fraction.formatted(.percent)) && bar.fraction == fraction)
        }
        cell.showFreeSpace(nil)
        #expect(cell.accessibilityHelp() == "Drive help" && bar.isHidden)
    }

    @Test(arguments: [140, 180, 230] as [CGFloat])
    func reusingADiskRowReleasesThePreviousControlAndItsAction(width: CGFloat) throws {
        let cell = SidebarCellView(frame: NSRect(x: 0, y: 0, width: width, height: 28))
        let usage = try #require(cell.subviews.compactMap { $0 as? DiskUsageBar }.first)
        let eject = try #require(cell.subviews.compactMap { $0 as? NSButton }.first { !($0 is CloudProgressButton) })
        let progress = cell.cloudButton
        var opened = 0, ejected = 0
        for _ in 0..<2 {
            cell.configure(title: "Backup", symbol: "externaldrive",
                           ejection: .init(isUnderway: { false }, perform: { ejected += 1 }),
                           space: VolumeSpace(free: 500, total: 1000))
            cell.layoutSubtreeIfNeeded()
            #expect(progress.isHidden && !eject.isHidden && !usage.isHidden)
            #expect(usage.frame.maxX <= eject.frame.minX && cell.bounds.contains(usage.frame))
            eject.performClick(nil)

            cell.configure(title: "iCloud Drive", symbol: "icloud",
                           progress: .init(fraction: 0.75, help: "In progress", showFiles: { _ in opened += 1 }))
            cell.layoutSubtreeIfNeeded()
            #expect(!progress.isHidden && eject.isHidden && usage.isHidden)
            progress.performClick(nil)

            cell.configure(title: "Favorite", symbol: "folder")
            #expect(progress.isHidden && eject.isHidden && usage.isHidden && progress.onClick == nil)
            #expect(cell.toolTip == nil && cell.accessibilityHelp() == nil)
        }
        #expect(opened == 2 && ejected == 2)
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

    @Test func onlyUsedSpaceDrawsAFill() throws {
        let bar = DiskUsageBar(frame: NSRect(x: 0, y: 0, width: 100, height: 3))
        func opacity(_ fraction: Double) throws -> CGFloat {
            bar.fraction = fraction
            let bitmap = try #require(bar.bitmapImageRepForCachingDisplay(in: bar.bounds))
            bar.cacheDisplay(in: bar.bounds, to: bitmap)
            let pixel = try #require(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2))
            return pixel.alphaComponent
        }
        let empty = try opacity(0)
        #expect(try opacity(.nan) == empty)
        #expect(try opacity(0.25) == empty)
        let fill = try opacity(0.85)
        #expect(fill > empty)
        #expect(try opacity(1) == fill)
    }
}
