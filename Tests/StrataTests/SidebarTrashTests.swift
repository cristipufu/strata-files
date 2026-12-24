import AppKit
import Testing
@testable import Strata
@testable import StrataFiles
@testable import StrataModel
@testable import StrataQueue

@MainActor struct SidebarTrashTests {
    @Test func bothModesShareOneReadAndIgnoreReplacedOrClosedRequests() async throws {
        let files = try TestTree("Home/", "untouched")
        let environment = try IndependentEnvironment(readPlaces: { _ in .init() }, homeFolder: files.url("Home"))
        environment.preferences.sidebarShowsTree = true
        let old = PreviewReadGate<String>(), closing = PreviewReadGate<String>()
        var reads = 0
        let sidebar = SidebarViewController(services: environment.services) {
            reads += 1
            switch reads {
            case 1: return (try? await old.read()) ?? "trash"
            case 2: return "trash.fill"
            case 3: return (try? await closing.read()) ?? "trash"
            default:
                Issue.record("Unexpected Trash read")
                return "trash"
            }
        }
        defer {
            sidebar.stopBackgroundWork()
            old.finish(.failure(CancellationError()))
            closing.finish(.failure(CancellationError()))
            withExtendedLifetime(environment) {}
        }
        sidebar.loadViewIfNeeded()
        let tree = try #require(sidebar.children.compactMap { $0 as? FolderTreeController }.first)
        let outline = try #require(tree.focusView as? NSOutlineView)
        let first = try #require(sidebar.trashRead)
        await old.waitUntilStarted()
        let other = OperationLog(storage: environment.storage, copies: environment.services.copies)
        NotificationCenter.default.post(name: .operationLogChanged, object: other)
        #expect(!first.isCancelled)
        NotificationCenter.default.post(name: .operationLogChanged, object: environment.services.transfers.history)
        try #require(first.isCancelled)
        await sidebar.trashRead?.value
        old.finish(.success("trash"))
        await first.value
        let placesItem = try #require(sidebar.sections.flatMap(\.items).first { $0.url == Trash.home })
        let treeItem = try #require((0..<outline.numberOfRows).compactMap { outline.item(atRow: $0) as? FolderNode }
            .first { $0.kind == .trash })
        #expect(reads == 2 && placesItem.symbol == "trash.fill" && treeItem.symbol == "trash.fill")

        NotificationCenter.default.post(name: .trashChanged, object: nil)
        let last = try #require(sidebar.trashRead)
        await closing.waitUntilStarted()
        sidebar.stopBackgroundWork()
        #expect(last.isCancelled && sidebar.trashRead == nil)
        closing.finish(.success("trash"))
        await last.value
        NotificationCenter.default.post(name: .trashChanged, object: nil)
        #expect(sidebar.trashRead == nil && !tree.isActive)
        #expect(reads == 3 && placesItem.symbol == "trash.fill" && treeItem.symbol == "trash.fill")
        #expect(files.snapshot() == ["Home/", "untouched"])
    }
}
