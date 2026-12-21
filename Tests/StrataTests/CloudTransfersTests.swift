import AppKit
import Testing
@testable import Strata
@testable import StrataModel

@MainActor struct CloudTransfersTests {
    /// Stands in for macOS's published progress.
    private final class Publisher {
        private var handlers: [URL: [UUID: ProgressFeed.Handler]] = [:]
        private var unpublish: [ObjectIdentifier: [@Sendable () -> Void]] = [:]
        var followed: Set<URL> { Set(handlers.filter { !$0.value.isEmpty }.keys) }

        func subscribe(_ url: URL, _ handler: @escaping ProgressFeed.Handler) -> () -> Void {
            let id = UUID()
            handlers[url, default: [:]][id] = handler
            return { self.handlers[url]?[id] = nil }
        }

        func publish(_ progress: Progress, at url: URL) {
            for handler in (handlers[url] ?? [:]).values {
                if let end = handler(progress) { unpublish[ObjectIdentifier(progress), default: []].append(end) }
            }
        }

        func end(_ progress: Progress) { unpublish.removeValue(forKey: ObjectIdentifier(progress))?.forEach { $0() } }
    }

    private actor Searches {
        private(set) var count = 0
        private let folders: [URL]
        init(_ folders: [URL]) { self.folders = folders }
        func find() -> [URL] { count += 1; return folders }
    }

    private let drive = URL(filePath: "/strata-cloud-fixture/Mobile Documents/com~apple~CloudDocs", directoryHint: .isDirectory)
    private var movies: URL { drive.appending(path: "Movies", directoryHint: .isDirectory) }

    private func total(_ completed: Int64, of size: Int64, files: Int, finished: Int = 0, kind: Progress.FileOperationKind = .downloading) -> Progress {
        let progress = Progress(parent: nil, userInfo: [.fileTotalCountKey: files, .fileCompletedCountKey: finished, .fileOperationKindKey: kind])
        progress.totalUnitCount = size
        progress.completedUnitCount = completed
        return progress
    }

    private func file(_ name: String, _ completed: Int64, of size: Int64, kind: Progress.FileOperationKind = .downloading) -> Progress {
        let progress = Progress(parent: nil, userInfo: [.fileURLKey: movies.appending(path: name), .fileOperationKindKey: kind])
        progress.totalUnitCount = size
        progress.completedUnitCount = completed
        return progress
    }

    private func wait(_ condition: () -> Bool) async throws -> Bool {
        for _ in 0..<250 {
            if condition() { return true }
            try await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    @Test func theToolsListGivesFoldersInsideTheDriveOnly() {
        let status = """
        1 containers matching 'com.apple.CloudDocs'
            \u{1b}[4mClient Truth Unclean Items:\u{1b}[0m
            Under \u{1b}[1m/Work/Videos\u{1b}[0m
                r:1 n:"T{2}p.m4v" Under /not/a/folder
            Under /Work/Videos
            Under /Desktop
            Under /../../etc
            Under /
        """
        #expect(CloudTransfers.folders(in: status, drive: drive).map(\.path)
            == [drive.path + "/Work/Videos", drive.path + "/Desktop", drive.path])
        #expect(CloudTransfers.folders(in: "", drive: drive).isEmpty)
    }

    @Test func nothingIsFollowedBeforeStartAndOnlyTheTotalUntilTheFilesAreListed() async throws {
        let publisher = Publisher(), searches = Searches([movies])
        let transfers = CloudTransfers(drive: drive, subscribe: publisher.subscribe, findFolders: { _ in await searches.find() })
        #expect(publisher.followed.isEmpty)
        transfers.start()
        transfers.start()
        #expect(publisher.followed == [drive.deletingLastPathComponent()])
        let overall = total(25, of: 100, files: 2)
        publisher.publish(overall, at: drive.deletingLastPathComponent())
        #expect(try await wait { transfers.isActive })
        #expect(transfers.amount.fraction == 0.25 && transfers.isDownloading && !transfers.isUploading)
        #expect(transfers.waiting == 2 && transfers.files.isEmpty && transfers.search == nil)
        #expect(await searches.count == 0)
        publisher.end(overall)
        #expect(try await wait { !transfers.isActive })
    }

    @Test func theListNamesEachFileBothWaysAndStopsFollowingWhenItCloses() async throws {
        let publisher = Publisher(), searches = Searches([movies])
        let transfers = CloudTransfers(drive: drive, subscribe: publisher.subscribe, findFolders: { _ in await searches.find() },
                                       delay: { _ in try? await Task.sleep(for: .seconds(3600)) })
        transfers.start()
        let parent = drive.deletingLastPathComponent()
        publisher.publish(total(10, of: 100, files: 3, finished: 1), at: parent)
        publisher.publish(total(5, of: 100, files: 2, kind: .uploading), at: parent)
        #expect(try await wait { transfers.isDownloading && transfers.isUploading })
        let list = CloudTransfersList(transfers: transfers)
        _ = list.view
        list.viewWillAppear()
        #expect(transfers.isSearching)
        #expect(try await wait { publisher.followed.contains(movies) })
        let trip = file("Trip.m4v", 1, of: 4)
        publisher.publish(trip, at: movies)
        publisher.publish(file("Home Video.mov", 3, of: 4, kind: .uploading), at: movies)
        #expect(try await wait { list.files.count == 2 })
        #expect(list.files.map(\.url.lastPathComponent) == ["Home Video.mov", "Trip.m4v"])
        #expect(list.files.map(\.isUpload) == [true, false] && list.files.map(\.amount.fraction) == [0.75, 0.25])
        #expect(transfers.waiting == 2 && !list.note.isHidden && list.heading.stringValue.contains(String(localized: "Uploading")))
        let cell = try #require(list.tableView(list.table, viewFor: nil, row: 1) as? CloudTransferCell)
        #expect(cell.name.stringValue == "Trip.m4v" && cell.bar.doubleValue == 0.25 && cell.detail.stringValue.contains("Movies"))

        trip.completedUnitCount = 2
        #expect(try await wait { list.files.last?.amount.fraction == 0.5 })
        publisher.end(trip)
        #expect(try await wait { list.files.count == 1 })
        #expect(await searches.count == 1)
        list.viewDidDisappear()
        #expect(publisher.followed == [parent] && transfers.search == nil && transfers.files.isEmpty)
    }

    @Test func stopCancelsOnlyTheDownloadItIsOn() async throws {
        let publisher = Publisher(), searches = Searches([movies])
        let transfers = CloudTransfers(drive: drive, subscribe: publisher.subscribe, findFolders: { _ in await searches.find() },
                                       delay: { _ in try? await Task.sleep(for: .seconds(3600)) })
        transfers.start()
        publisher.publish(total(0, of: 16, files: 4), at: drive.deletingLastPathComponent())
        #expect(try await wait { transfers.isActive })
        let list = CloudTransfersList(transfers: transfers)
        _ = list.view
        list.viewWillAppear()
        #expect(try await wait { publisher.followed.contains(movies) })
        let first = file("1.mov", 1, of: 4), second = file("2.mov", 1, of: 4)
        let fixed = file("3.mov", 1, of: 4), upload = file("4.mov", 1, of: 4, kind: .uploading)
        fixed.isCancellable = false
        for progress in [first, second, fixed, upload] { publisher.publish(progress, at: movies) }
        #expect(try await wait { list.files.count == 4 })
        func cell(_ row: Int) throws -> CloudTransferCell {
            let cell = try #require(list.tableView(list.table, viewFor: nil, row: row) as? CloudTransferCell)
            cell.frame = NSRect(x: 0, y: 0, width: 340, height: 46)
            cell.layoutSubtreeIfNeeded()
            return cell
        }
        #expect(try (0..<4).map { try cell($0).stopButton.isHidden } == [false, false, true, true])
        #expect(try cell(1).bar.frame.maxX < cell(1).stopButton.frame.minX && cell(3).bar.frame.maxX > cell(1).bar.frame.maxX)
        try cell(1).stopButton.performClick(nil)
        #expect([first, second, fixed, upload].map(\.isCancelled) == [false, true, false, false])
        #expect(list.files.map(\.canStop) == [true, false, false, false])
        for name in ["3.mov", "4.mov", "gone.mov"] { transfers.stopDownload(of: movies.appending(path: name)) }
        #expect(!fixed.isCancelled && !upload.isCancelled && !first.isCancelled)
        list.viewDidDisappear()
    }

    @Test func uploadsPublishedTwiceCountOnce() async throws {
        let publisher = Publisher()
        let transfers = CloudTransfers(drive: drive, subscribe: publisher.subscribe, findFolders: { _ in [] })
        transfers.start()
        let parent = drive.deletingLastPathComponent()
        let first = total(40, of: 100, files: 3, kind: .uploading)
        publisher.publish(first, at: parent)
        publisher.publish(total(41, of: 100, files: 3, kind: .uploading), at: parent)
        publisher.publish(total(10, of: 50, files: 1), at: parent)
        #expect(try await wait { transfers.amount == .init(completed: 51, total: 150) })
        #expect(transfers.waiting == 4 && transfers.isUploading && transfers.isDownloading)
        publisher.end(first)
        try await Task.sleep(for: .milliseconds(100))
        #expect(transfers.amount == .init(completed: 51, total: 150) && transfers.waiting == 4)
    }

    @Test func searchesGrowFurtherApartAndStopOnceEveryFileIsKnown() async throws {
        let publisher = Publisher(), searches = Searches([movies])
        let (waits, delays) = AsyncStream<(Duration, CheckedContinuation<Void, Never>)>.makeStream()
        let transfers = CloudTransfers(drive: drive, subscribe: publisher.subscribe, findFolders: { _ in await searches.find() },
                                       delay: { duration in await withCheckedContinuation { delays.yield((duration, $0)) } })
        transfers.start()
        publisher.publish(total(0, of: 4, files: 1), at: drive.deletingLastPathComponent())
        #expect(try await wait { transfers.isActive })
        transfers.beginListing()
        var pending = waits.makeAsyncIterator()
        let first = try #require(await pending.next())
        first.1.resume()
        let second = try #require(await pending.next())
        #expect(second.0 == first.0 * 2)
        publisher.publish(file("Trip.m4v", 1, of: 4), at: movies)
        #expect(try await wait { transfers.waiting == 0 })
        second.1.resume()
        #expect(try await wait { transfers.search == nil })
        #expect(await searches.count == 2)
        transfers.endListing()
    }

    @Test func thePieIsOneFaintShade() throws {
        func shades(_ name: NSAppearance.Name) throws -> Set<Int> {
            let button = CloudProgressButton(frame: NSRect(x: 0, y: 0, width: 20, height: 20))
            button.appearance = NSAppearance(named: name)
            button.fraction = 0.25
            let image = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 40, pixelsHigh: 40, bitsPerSample: 8, samplesPerPixel: 4,
                                                      hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            image.size = button.bounds.size
            button.cacheDisplay(in: button.bounds, to: image)
            // Inside the pie, out towards the ring, and where they overlap.
            return Set([(24, 14), (30, 14), (24, 6)].map { Int(((image.colorAt(x: $0.0, y: $0.1)?.alphaComponent ?? 0) * 100).rounded()) })
        }
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            let found = try shades(name)
            #expect(found.count == 1 && found.allSatisfy { (44...48).contains($0) })
        }
    }

    @Test func theSidebarsPieTakesTheEjectButtonsPlaceOnlyWhileFilesMove() throws {
        let cell = SidebarCellView(frame: NSRect(x: 0, y: 0, width: 180, height: 26))
        var clicks = 0
        cell.configure(title: String(repeating: "iCloud ", count: 15), symbol: "icloud")
        cell.layoutSubtreeIfNeeded()
        let name = try #require(cell.subviews.compactMap { $0 as? NSTextField }.first { $0.stringValue.hasPrefix("iCloud") })
        let full = name.frame.maxX
        #expect(cell.cloudButton.isHidden)
        cell.showCloudProgress(.init(fraction: 0.25, help: "Downloading", showFiles: { _ in clicks += 1 }))
        cell.layoutSubtreeIfNeeded()
        #expect(!cell.cloudButton.isHidden && cell.cloudButton.fraction == 0.25 && cell.cloudButton.toolTip == "Downloading")
        #expect(name.frame.maxX < cell.cloudButton.frame.minX && cell.cloudButton.frame.width >= 20)
        cell.cloudButton.performClick(nil)
        #expect(clicks == 1)
        cell.showCloudProgress(nil)
        cell.layoutSubtreeIfNeeded()
        #expect(cell.cloudButton.isHidden && name.frame.maxX == full)
    }
}
