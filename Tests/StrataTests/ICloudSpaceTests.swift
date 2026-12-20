import AppKit
import Testing
@testable import Strata
@testable import StrataModel

@MainActor struct ICloudSpaceTests {
    private final class Account {
        var answers: [Int64?]
        var reads = 0
        var asked: [String] = []
        init(_ answers: Int64?...) { self.answers = answers }

        func free() -> Int64? {
            defer { reads += 1 }
            return answers[min(reads, answers.count - 1)]
        }
    }

    private func cache(_ account: Account, inICloud names: Set<String>, now: @escaping @Sendable () -> Date = Date.init) -> VolumeCapacityCache {
        VolumeCapacityCache(reader: VolumeSpaceReader(
            capacity: { _ in VolumeSpace(free: 100, total: 1000, volumeID: "disk") }, includingReclaimable: { _ in 300 },
            isInICloud: { folder in await MainActor.run { account.asked.append(folder.lastPathComponent); return names.contains(folder.lastPathComponent) } },
            iCloudFree: { await account.free() }), workspace: NotificationCenter(), now: now,
            mounts: { [MountPoints.Volume(path: "/", device: 1, type: 1, isLocal: true)] })
    }

    @Test func theToolsAnswerIsReadAndAnythingElseIsNoAnswer() {
        #expect(ICloudReader.free(in: "73202007207 bytes of quota remaining in personal account\n") == 73_202_007_207)
        #expect(ICloudReader.free(in: "a warning\n0 bytes of quota remaining in personal account") == 0)
        for other in ["", "not signed in", "-5 bytes of quota remaining in personal account", "many bytes of quota remaining", "12 bytes"] {
            #expect(ICloudReader.free(in: other) == nil, "\(other)")
        }
    }

    @Test func panesShareOneReadAndReuseItForAMinute() async {
        let account = Account(500, 400), clock = TestClock()
        let shared = cache(account, inICloud: ["Desktop"], now: clock.now)
        let first = BrowserVolumeSpace(cache: shared), second = BrowserVolumeSpace(cache: shared)
        for space in [first, second] {
            space.show(URL(filePath: "/strata-icloud-fixture/Desktop"))
            space.refresh {}
        }
        await first.iCloudTask?.value
        await second.iCloudTask?.value
        #expect(first.iCloudFree == 500 && second.iCloudFree == 500 && account.reads == 1)
        first.refresh {}
        #expect(first.iCloudTask == nil)
        clock.advance(by: 61)
        first.refresh {}
        #expect(first.iCloudFree == 500)
        await first.iCloudTask?.value
        #expect(first.iCloudFree == 400 && account.reads == 2)
        #expect(account.asked == ["Desktop", "Desktop"])
    }

    @Test func anOrdinaryFolderNeverAsksForTheAccountsSpace() async {
        let account = Account(500)
        let space = BrowserVolumeSpace(cache: cache(account, inICloud: []))
        space.show(URL(filePath: "/strata-icloud-fixture/Downloads"))
        space.refresh {}
        await space.capacityTask?.value
        await space.iCloudTask?.value
        space.refresh {}
        #expect(!space.isInICloud && space.iCloudFree == nil && space.value?.free == 100)
        #expect(space.iCloudTask == nil && account.reads == 0 && account.asked == ["Downloads"])
    }

    @Test func iCloudDriveIsKnownAtOnceAndALateAnswerNeverReachesTheNextFolder() async {
        let account = Account(500)
        let space = BrowserVolumeSpace(cache: cache(account, inICloud: []))
        space.show(Places.home.appending(path: "Library/Mobile Documents/com~apple~CloudDocs/Work"))
        #expect(space.isInICloud)
        space.refresh {}
        let late = space.iCloudTask
        space.show(URL(filePath: "/strata-icloud-fixture/Downloads"))
        await late?.value
        #expect(!space.isInICloud && space.iCloudFree == nil && account.asked.isEmpty)
    }

    @Test func theStatusBarShowsICloudsSpaceAndNeverTheDisksInItsPlace() async throws {
        let tree = try TestTree("Desktop/", "Downloads/")
        for answer in [Int64?.some(5_000_000), nil] {
            let account = Account(answer)
            let environment = try IndependentEnvironment(volumeSpace: cache(account, inICloud: ["Desktop"]))
            defer { withExtendedLifetime(environment) {} }
            let browser = BrowserViewController(services: environment.services)
            let window = FooterTestWindow(browser: browser)
            defer { browser.stopBackgroundWork(); withExtendedLifetime(window) {} }

            func open(_ name: String) async {
                browser.load(tree.url(name))
                await browser.directoryReads.task?.value
                browser.refreshVolumeSpaceIfVisible()
                await browser.loading.space.capacityTask?.value
                await browser.loading.space.iCloudTask?.value
            }
            await open("Desktop")
            let shown = answer.map { String(localized: "\(Format.bytes($0)) available on iCloud") }
            #expect(browser.footer.capacity == shown ?? "")
            #expect(browser.volumeSpaceDescription?.contains(Format.bytes(900)) == true)
            #expect(shown.map { browser.volumeSpaceDescription?.hasPrefix($0) == true } ?? true)
            await open("Downloads")
            #expect(browser.footer.capacity == String(localized: "\(Format.bytes(100)) free"))
        }
        #expect(tree.snapshot() == ["Desktop/", "Downloads/"])
    }
}
