import AppKit
import Testing
@testable import Strata
@testable import StrataModel

@MainActor struct ICloudSpaceTests {
    private func cache() -> VolumeCapacityCache {
        VolumeCapacityCache(reader: VolumeSpaceReader(
            capacity: { root in VolumeSpace(free: root.path == "/" ? 100 : 200, total: 1000, volumeID: root.path) },
            includingReclaimable: { _ in 300 }), workspace: NotificationCenter(),
            mounts: { [MountPoints.Volume(path: "/", device: 1, type: 1, isLocal: true),
                       MountPoints.Volume(path: "/Volumes/Backup", device: 2, type: 1, isLocal: true)] })
    }

    @Test func freeSpaceAlwaysIdentifiesTheDiskIncludingCloudAndRedirectedLocations() async throws {
        let cloud = "Library/Mobile Documents/com~apple~CloudDocs"
        let tree = try TestTree("Desktop/", "Documents/", "Downloads/", "\(cloud)/")
        let environment = try IndependentEnvironment(volumeSpace: cache(), homeFolder: tree.root)
        defer { withExtendedLifetime(environment) {} }
        let browser = BrowserViewController(services: environment.services)
        let window = FooterTestWindow(browser: browser)
        defer { browser.stopBackgroundWork(); withExtendedLifetime(window) {} }
        for folder in [cloud, "Desktop", "Documents", "Downloads"] {
            browser.load(tree.url(folder))
            await browser.directoryReads.task?.value
            browser.refreshVolumeSpaceIfVisible()
            await browser.loading.space.capacityTask?.value
            #expect(browser.footer.capacity == String(localized: "\(Format.bytes(100)) free on disk"))
            #expect(browser.volumeSpaceDescription?.contains(Format.bytes(900)) == true)
        }
    }

    @Test func cachedCapacityCallbackMayMoveThePaneToAnotherVolume() async {
        let cache = cache()
        let cloud = CloudFolders.iCloudDrive(in: URL(filePath: "/strata-icloud-fixture"))
        let other = URL(filePath: "/Volumes/Backup/Work")
        let pane = BrowserVolumeSpace(cache: cache)
        pane.show(cloud)
        pane.refresh {}
        await pane.capacityTask?.value
        #expect(pane.value?.free == 100)
        pane.show(nil)
        pane.show(cloud)
        pane.refresh {
            pane.show(other)
            pane.refresh {}
        }
        await pane.capacityTask?.value
        #expect(pane.value?.free == 200)
        #expect(cache.disk(for: cloud)?.isObserved == false)
        #expect(cache.disk(for: other)?.isObserved == true)
        pane.cancelReads()
    }
}
