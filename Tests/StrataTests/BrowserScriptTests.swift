import AppKit
import Testing
@testable import Strata
@testable import StrataFiles
@testable import StrataModel

@MainActor struct BrowserScriptTests {
    private typealias Descriptor = NSAppleEventDescriptor

    private func event(_ code: String, _ paths: Descriptor? = nil, newWindow: Descriptor? = nil) -> Descriptor {
        let event = Descriptor(eventClass: BrowserScript.code("StFl"), eventID: BrowserScript.code(code),
                               targetDescriptor: .currentProcess(), returnID: AEReturnID(kAutoGenerateReturnID),
                               transactionID: AETransactionID(kAnyTransactionID))
        if let paths { event.setParam(paths, forKeyword: keyDirectObject) }
        if let newWindow { event.setParam(newWindow, forKeyword: BrowserScript.code("NwWn")) }
        return event
    }

    private func list(_ urls: [URL]) -> Descriptor {
        let paths = Descriptor.list()
        for url in urls { paths.insert(Descriptor(string: url.path), at: 0) }
        return paths
    }

    private func folder(_ pane: Descriptor?) -> String? {
        pane?.forKeyword(BrowserScript.code("FlPa"))?.stringValue
    }

    private func selection(_ pane: Descriptor?) throws -> [String] {
        let items = try #require(pane?.forKeyword(BrowserScript.code("SlPs")))
        #expect(items.descriptorType == typeAEList)
        return (0..<items.numberOfItems).compactMap { items.atIndex($0 + 1)?.stringValue }
    }

    private func bounds(_ window: Descriptor) throws -> [Int32] {
        let edges = try #require(window.forKeyword(BrowserScript.code("pbnd")))
        try #require(edges.descriptorType == typeAEList && edges.numberOfItems == 4)
        return try (1...4).map { index in
            let edge = try #require(edges.atIndex(index))
            #expect(edge.descriptorType == typeSInt32)
            return edge.int32Value
        }
    }

    @Test func noBrowserHasNoFrontPaneAndReadsNeverOpenOrActivateWindows() async throws {
        let fixture = try NavigationFixture()
        defer { fixture.close() }
        let front = try await fixture.delegate.execute(BrowserScript(event("FrPn"))).get()
        let windows = try await fixture.delegate.execute(BrowserScript(event("LsBW"))).get()
        #expect(front?.typeCodeValue == BrowserScript.code("msng"))
        #expect(windows?.descriptorType == typeAEList)
        #expect(windows?.numberOfItems == 0)
        #expect(fixture.controllers.isEmpty && fixture.windows.activations == 0)
    }

    private final class ScriptWindow: NSWindow {
        var minimized = false
        override var isMiniaturized: Bool { minimized }
    }

    @Test func windowRecordsFollowTheTitleFrameAndDockStateWithoutShowingTheWindow() async throws {
        let fixture = try NavigationFixture()
        defer { fixture.close() }
        let owner = fixture.delegate.openWindow(at: fixture.tree.url("one"))
        await fixture.settle()
        let original = try #require(owner.window)
        fixture.windows.primaryScreenTop = 1080
        let window = ScriptWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        owner.window = window
        defer {
            owner.window = original
            window.close()
        }

        let title = "Résumé — 旅行"
        window.title = title
        window.setFrame(NSRect(x: -450, y: 760, width: 800, height: 480), display: false)
        window.minimized = true
        let first = try await fixture.delegate.execute(.windows).get()
        let record = try #require(first?.atIndex(1))
        #expect(record.forKeyword(BrowserScript.code("pnam"))?.stringValue == title)
        let minimized = try #require(record.forKeyword(BrowserScript.code("pmnd")))
        #expect(minimized.descriptorType == typeBoolean && minimized.booleanValue)
        #expect(try bounds(record) == [-450, -160, 350, 320])

        fixture.windows.primaryScreenTop = 1440
        window.title = "Updated"
        window.minimized = false
        window.setFrameOrigin(NSPoint(x: 90, y: 890))
        let next = try await fixture.delegate.execute(.windows).get()
        let updated = try #require(next?.atIndex(1))
        #expect(updated.forKeyword(BrowserScript.code("pnam"))?.stringValue == "Updated")
        #expect(updated.forKeyword(BrowserScript.code("pmnd"))?.booleanValue == false)
        #expect(try bounds(updated) == [90, 70, 890, 550])
        #expect(!window.isVisible && fixture.windows.shown.isEmpty && fixture.windows.activations == 0)
    }

    @Test func unavailableScreenCoordinatesLeaveTheRestOfTheWindowRecordIntact() async throws {
        let fixture = try NavigationFixture()
        defer { fixture.close() }
        let owner = fixture.delegate.openWindow(at: fixture.tree.url("one"))
        await fixture.settle()
        for top: CGFloat? in [nil, .infinity, .nan, .greatestFiniteMagnitude] {
            fixture.windows.primaryScreenTop = top
            let windows = try await fixture.delegate.execute(.windows).get()
            let record = try #require(windows?.atIndex(1))
            #expect(record.forKeyword(BrowserScript.code("pbnd"))?.typeCodeValue == BrowserScript.code("msng"))
            #expect(folder(record.forKeyword(BrowserScript.code("PnLs"))?.atIndex(1)) == owner.location.path)
        }
    }

    @Test func frontAndAllWindowsAgreeOnTheActiveSideAndSelections() async throws {
        let fixture = try NavigationFixture()
        defer { fixture.close() }
        let tree = fixture.tree
        let other = fixture.delegate.openWindow(at: tree.url("other"))
        let owner = fixture.delegate.openWindow(at: tree.url("last"), secondPane: tree.url("one"))
        await fixture.settle()
        fixture.environment.services.windowSession.windowBecameKey(owner)
        owner.activate(owner.panes[1])
        let files = [tree.url("one/file.txt"), tree.url("one/second.txt")]
        owner.browser.select(files)

        let front = try await fixture.delegate.execute(.frontPane).get()
        let windows = try await fixture.delegate.execute(.windows).get()
        #expect(folder(front) == owner.location.path)
        #expect(try selection(front).sorted() == files.map { $0.lexicallyStandardized.path }.sorted())
        #expect(windows?.numberOfItems == 2)
        let first = try #require(windows?.atIndex(1))
        let window = try #require(owner.window)
        #expect(first.forKeyword(BrowserScript.code("WnID"))?.int32Value == Int32(window.windowNumber))
        #expect(first.forKeyword(BrowserScript.code("AcIx"))?.int32Value == 2)
        let panes = first.forKeyword(BrowserScript.code("PnLs"))
        #expect(panes?.numberOfItems == 2)
        #expect(folder(panes?.atIndex(1)) == owner.panes[0].location.path)
        #expect(folder(panes?.atIndex(2)) == folder(front))
        #expect(try selection(panes?.atIndex(2)) == selection(front))
        let otherWindow = try #require(windows?.atIndex(2))
        #expect(otherWindow.forKeyword(BrowserScript.code("pnam"))?.stringValue == other.window?.title)
        let second = otherWindow.forKeyword(BrowserScript.code("PnLs"))
        #expect(second?.numberOfItems == 1)
        #expect(folder(second?.atIndex(1)) == other.location.path)
        #expect(fixture.windows.activations == 0)
    }

    @Test func eachNativeGroupReportsOnlyTheSelectedWindowAndItsVisiblePaneTabs() async throws {
        let tree = try TestTree("hidden/", "left/", "previous/", "shown/")
        let windows = RecordingWindows()
        defer { windows.detach() }
        let environment = try PreviewEnvironment(tree, windows: windows.boundary)
        let delegate = AppDelegate(browserServices: environment.services)
        let hidden = try windows.open(tree.url("hidden"), services: environment.services)
        let front = try #require(windows.boundary.openTab(at: tree.url("left"), in: hidden, secondPane: tree.url("previous")))
        windows.boundary.selectTab(try #require(front.window))
        let shown = try #require(front.openPaneTab(at: tree.url("shown"), inSide: 1))
        for pane in front.allPanes { await pane.browser.directoryReads.task?.value }
        try #require(front.pane === shown && front.allPanes.count == 3)

        let title = try #require(front.window?.title)
        let result = try await delegate.execute(.windows).get()
        #expect(result?.numberOfItems == 1)
        #expect(result?.atIndex(1)?.forKeyword(BrowserScript.code("pnam"))?.stringValue == title)
        let panes = result?.atIndex(1)?.forKeyword(BrowserScript.code("PnLs"))
        #expect(panes?.numberOfItems == 2)
        #expect(folder(panes?.atIndex(1)) == tree.url("left").lexicallyStandardized.path)
        #expect(folder(panes?.atIndex(2)) == tree.url("shown").lexicallyStandardized.path)
        let active = try await delegate.execute(.frontPane).get()
        #expect(folder(active) == folder(panes?.atIndex(2)))
    }

    @Test func readsTheCurrentColumnAndItsSelection() async throws {
        let fixture = try NavigationFixture()
        defer { fixture.close() }
        let tree = fixture.tree
        let owner = fixture.delegate.openWindow(at: tree.url("one"))
        await fixture.settle()
        owner.browser.setMode(.columns, remember: false)
        owner.browser.select([tree.url("one/two")])
        let columns = fixture.columns(in: owner.browser)
        try #require(columns.count == 2)
        await columns[1].directoryReads.task?.value
        let file = tree.url("one/two/nested.txt")
        owner.browser.select([file])

        let front = try await fixture.delegate.execute(.frontPane).get()
        #expect(folder(front) == tree.url("one/two").lexicallyStandardized.path)
        #expect(try selection(front) == [file.lexicallyStandardized.path])
    }

    @Test func revealPrefersAnExistingPaneUnlessTheSenderChoosesTheFrontWindow() async throws {
        let fixture = try NavigationFixture()
        defer { fixture.close() }
        let tree = fixture.tree
        let first = fixture.delegate.openWindow(at: tree.url("last"))
        let other = fixture.delegate.openWindow(at: tree.url("one"))
        await fixture.settle()
        let items = list([tree.url("one/file.txt"), tree.url("one/second.txt")])
        _ = try await fixture.delegate.execute(BrowserScript(event("RvPa", items))).get()
        await fixture.settle()
        #expect(other.browser.selectedURLs.map(\.lastPathComponent).sorted() == ["file.txt", "second.txt"])
        #expect(first.location.lastPathComponent == "last")
        #expect(fixture.windows.shown.last === other.window)

        fixture.environment.services.windowSession.windowBecameKey(first)
        let revealHere = event("RvPa", Descriptor(string: tree.url("one/two").path), newWindow: Descriptor(boolean: false))
        _ = try await fixture.delegate.execute(BrowserScript(revealHere)).get()
        await fixture.settle()
        #expect(first.location.lastPathComponent == "one")
        #expect(first.browser.selectedURLs.map(\.lastPathComponent) == ["two"])
        #expect(fixture.controllers.count == 2)
        #expect(fixture.tree.snapshot() == fixture.before)
    }

    @Test func openEntersAFolderAndExplicitWindowsStaySeparate() async throws {
        let fixture = try NavigationFixture()
        defer { fixture.close() }
        let tree = fixture.tree
        let owner = fixture.delegate.openWindow(at: tree.url("last"), secondPane: tree.url("other"))
        await fixture.settle()
        owner.activate(owner.panes[0])
        let open = event("OpPa", Descriptor(string: tree.url("one/two").path))
        _ = try await fixture.delegate.execute(BrowserScript(open)).get()
        await fixture.settle()
        #expect(owner.location.lastPathComponent == "two")
        #expect(owner.panes[1].location.lastPathComponent == "other")
        #expect(fixture.controllers.count == 1)

        let separate = event("OpPa", list([tree.url("one/file.txt"), tree.url("other")]), newWindow: Descriptor(boolean: true))
        _ = try await fixture.delegate.execute(BrowserScript(separate)).get()
        await fixture.settle()
        try #require(fixture.controllers.count == 3)
        #expect(fixture.windows.grouping.suffix(2).allSatisfy { $0 == .separate })
        #expect(fixture.controllers.allSatisfy { $0.isDualPane })
        #expect(fixture.controllers[1].panes[0].browser.selectedURLs.map(\.lastPathComponent) == ["file.txt"])
        #expect(fixture.controllers[2].location.lastPathComponent == "other")
        #expect(owner.location.lastPathComponent == "two")
        #expect(fixture.tree.snapshot() == fixture.before)
    }

    @Test(arguments: ["OpPa", "RvPa"])
    func scriptedArchivePathsAreSelectedAlongsideTheirSiblings(_ command: String) async throws {
        let fixture = try NavigationFixture()
        defer { fixture.close() }
        let tree = fixture.tree
        try tree.add(["one/archive.zip"])
        let before = tree.snapshot()
        let request = event(command, list([tree.url("one/archive.zip"), tree.url("one/file.txt")]))
        _ = try await fixture.delegate.execute(BrowserScript(request)).get()
        await fixture.settle()
        let owner = try #require(fixture.controllers.first)
        #expect(fixture.controllers.count == 1 && owner.location.lastPathComponent == "one")
        #expect(owner.browser.selectedURLs.map(\.lastPathComponent).sorted() == ["archive.zip", "file.txt"])
        #expect(fixture.environment.services.transfers.jobs.isEmpty && tree.snapshot() == before)
    }

    @Test func anExplicitFrontWindowNeverEndsARenameOrSilentlyOpensAnotherWindow() async throws {
        let fixture = try NavigationFixture()
        defer { fixture.close() }
        let tree = fixture.tree
        let owner = fixture.delegate.openWindow(at: tree.url("one"))
        await fixture.settle()
        owner.browser.setMode(.list, remember: false)
        owner.browser.beginRename(tree.url("one/file.txt"))
        defer { owner.browser.inlineRename.cancel() }
        try #require(owner.browser.inlineRename.isEditing)
        let here = try #require(Descriptor(descriptorType: typeFalse, data: Data()))
        let command = event("OpPa", Descriptor(string: tree.url("other").path), newWindow: here)
        let result = await fixture.delegate.execute(try BrowserScript(command))
        #expect(throws: BrowserScript.Failure.cancelled) { try result.get() }
        #expect(owner.browser.inlineRename.isEditing && owner.location.lastPathComponent == "one")
        #expect(fixture.controllers.count == 1 && fixture.windows.activations == 0)
        #expect(fixture.tree.snapshot() == fixture.before)
    }

    @Test func aNewWindowAtLaunchKeepsThePreviousLayoutAndTakesPrecedenceOverRestore() async throws {
        let previous = Workspace(name: "", tabs: [["/old", "/other"]])
        let fixture = try NavigationFixture(previousSession: previous)
        defer { fixture.close() }
        fixture.environment.preferences.reopenWindows = true
        let separate = try #require(Descriptor(descriptorType: typeTrue, data: Data()))
        let command = event("OpPa", Descriptor(string: fixture.tree.url("one").path), newWindow: separate)
        _ = try await fixture.delegate.execute(BrowserScript(command)).get()
        await fixture.delegate.openFirstWindows()
        await fixture.settle()
        let owner = try #require(fixture.controllers.first)
        #expect(fixture.controllers.count == 1 && owner.isDualPane)
        #expect(owner.panes.allSatisfy { $0.location.lastPathComponent == "one" })
    }

    @Test func malformedEventsAreRefusedAsAWhole() {
        let path = Descriptor(string: "/an absolute path/🗂")
        let mixed = Descriptor.list()
        mixed.insert(path, at: 0)
        mixed.insert(Descriptor(string: "relative"), at: 0)
        let invalid = [event("OpPa"), event("OpPa", .list()), event("RvPa", mixed),
                       event("RvPa", Descriptor(string: "file:///tmp")), event("OpPa", Descriptor(int32: 1)),
                       event("OpPa", Descriptor(string: "/first\0second")), event("OpPa", path, newWindow: path)]
        for request in invalid {
            #expect(throws: BrowserScript.Failure.invalid) { try BrowserScript(request) }
        }
        #expect(throws: BrowserScript.Failure.unsupported) { try BrowserScript(event("nope")) }
    }

    @Test(arguments: ["OpPa", "RvPa"])
    func aMissingLaterPathLeavesEveryPaneAlone(_ command: String) async throws {
        let fixture = try NavigationFixture()
        defer { fixture.close() }
        let tree = fixture.tree
        let owner = fixture.delegate.openWindow(at: tree.url("last"))
        await fixture.settle()
        let request = try BrowserScript(event(command, list([tree.url("one/file.txt"), tree.url("other/missing")])))
        let outcome = await fixture.delegate.execute(request)
        #expect(throws: BrowserScript.Failure.missing) { try outcome.get() }
        #expect(fixture.controllers.count == 1 && owner.location.lastPathComponent == "last")
        #expect(owner.pane.history.back.isEmpty && fixture.windows.shown.isEmpty)
    }

    @Test(arguments: ["servers", "containers", "clipboard"])
    func privateWorkingCopiesNeverAppearInRepliesOrAcceptScriptedNavigation(_ directory: String) async throws {
        let fixture = try NavigationFixture(reader: DirectoryReader { _, _, _ in [] })
        defer { fixture.close() }
        let privateFolder = fixture.tree.url("environment/\(directory)/private")
        try FileManager.default.createDirectory(at: privateFolder, withIntermediateDirectories: true)
        let owner = fixture.delegate.openWindow(at: privateFolder)
        await fixture.settle()
        let front = try await fixture.delegate.execute(.frontPane).get()
        #expect(front?.forKeyword(BrowserScript.code("FlPa"))?.typeCodeValue == BrowserScript.code("msng"))
        #expect(try selection(front).isEmpty)
        let request = try BrowserScript(event("OpPa", Descriptor(string: privateFolder.path), newWindow: Descriptor(boolean: true)))
        let result = await fixture.delegate.execute(request)
        #expect(throws: BrowserScript.Failure.missing) { try result.get() }
        #expect(fixture.controllers.count == 1 && fixture.controllers.first === owner)
    }

    @Test func resultsExposeOnlyLocalSelectionsAndNeverThePreviousFolder() async throws {
        let fixture = try NavigationFixture()
        defer { fixture.close() }
        let tree = fixture.tree
        let owner = fixture.delegate.openWindow(at: tree.url("one"))
        await fixture.settle()
        let visible = tree.url("one/file.txt")
        let staged = tree.url("environment/clipboard/private")
        try FileManager.default.createDirectory(at: staged, withIntermediateDirectories: true)
        let entries = [visible, staged].compactMap { FileEntry(url: $0) }
        try #require(entries.count == 2)
        owner.pane.navigate(to: .recents)
        owner.browser.showResults(entries, total: entries.count)
        owner.browser.select([visible, staged])
        try #require(owner.browser.selectedURLs.count == 2)

        let front = try await fixture.delegate.execute(.frontPane).get()
        #expect(front?.forKeyword(BrowserScript.code("FlPa"))?.typeCodeValue == BrowserScript.code("msng"))
        #expect(try selection(front) == [visible.lexicallyStandardized.path])
    }

    @Test func aLinkCanBeRevealedButCannotLeadIntoAPrivateFolder() async throws {
        let fixture = try NavigationFixture()
        defer { fixture.close() }
        let tree = fixture.tree
        let privateFolder = tree.url("environment/clipboard")
        let link = tree.url("one/link")
        try FileManager.default.createDirectory(at: privateFolder.appending(path: "child"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: privateFolder)
        let owner = fixture.delegate.openWindow(at: tree.url("last"))
        await fixture.settle()
        let open = await fixture.delegate.execute(.navigate([link], .open, .automatic))
        let reveal = await fixture.delegate.execute(.navigate([link.appending(path: "child")], .reveal, .automatic))
        #expect(throws: BrowserScript.Failure.missing) { try open.get() }
        #expect(throws: BrowserScript.Failure.missing) { try reveal.get() }
        #expect(owner.location.lastPathComponent == "last")
        _ = try await fixture.delegate.execute(.navigate([link], .reveal, .automatic)).get()
        await fixture.settle()
        #expect(owner.browser.selectedURLs.map(\.lastPathComponent) == ["link"])
    }
}
