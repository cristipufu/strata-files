import AppKit
import Testing
@testable import Strata
@testable import StrataDev
@testable import StrataModel

extension GitChangesTests {
    @MainActor private func choose(_ version: GitDiffVersion, in viewer: GitChangesController) async throws {
        let control = try #require(controls(NSSegmentedControl.self, in: viewer.view).first)
        control.selectedSegment = version.rawValue
        try #require(control.sendAction(control.action, to: control.target))
        await viewer.listing?.value
        await viewer.request?.value
    }

    @MainActor private func paths(in viewer: GitChangesController) throws -> Set<String> {
        let outline = try #require(controls(NSOutlineView.self, in: viewer.view).first)
        return Set((0..<outline.numberOfRows).compactMap { (outline.item(atRow: $0) as? GitChangesTree.Node)?.path })
    }

    @MainActor @Test func revisionControlFiltersTheTreeAndPatchTogether() async throws {
        let disk = try TestTree("Atlas/review/work.txt", "Atlas/review/index.txt", "Atlas/outside.txt")
        let root = disk.url("Atlas")
        try await git(["init", "-q"], in: root)
        try await git(["add", "."], in: root)
        try await git(["commit", "-qm", "base"], in: root)
        try disk.add(["Atlas/review/both.txt", "Atlas/review/new/child.txt"])
        try write("index only\n", to: "review/index.txt", in: disk)
        try write("added to index\n", to: "review/both.txt", in: disk)
        try write("outside\n", to: "outside.txt", in: disk)
        try await git(["add", "review/index.txt", "review/both.txt", "outside.txt"], in: root)
        try write("new working text\n", to: "review/both.txt", in: disk)
        try write("work only\n", to: "review/work.txt", in: disk)
        let snapshot = await status(disk)
        let services = try IndependentEnvironment(git: GitStatusStore(isEnabled: true)).services
        let child = try #require(snapshot.change(forFile: disk.url("Atlas/review/new/child.txt")))
        let viewer = GitChangesController(snapshot: snapshot, folder: "review", filter: .all, initial: child,
                                          clipboard: services.clipboard, preferences: services.preferences)
        defer { viewer.stop() }
        _ = viewer.view
        await viewer.listing?.value
        await viewer.request?.value
        #expect(viewer.current?.path == child.path)
        try await choose(.staged, in: viewer)
        #expect(try paths(in: viewer) == ["review/both.txt", "review/index.txt"])
        #expect(viewer.current?.path == "review/both.txt")
        #expect(controls(NSTextField.self, in: viewer.view).contains { $0.stringValue == "+1  −0" })
        try await choose(.unstaged, in: viewer)
        #expect(controls(NSTextField.self, in: viewer.view).contains { $0.stringValue == "+1  −1" })
        #expect(try paths(in: viewer) == ["review/both.txt", "review/work.txt", "review/new"])
        #expect(viewer.current?.path == "review/both.txt")
        try await choose(.all, in: viewer)
        #expect(try paths(in: viewer) == ["review/both.txt", "review/index.txt", "review/work.txt", "review/new"])

        let fromInspector = GitChangesController(snapshot: snapshot, folder: "review", filter: .staged,
                                                 clipboard: services.clipboard, preferences: services.preferences)
        defer { fromInspector.stop() }
        _ = fromInspector.view
        await fromInspector.listing?.value
        #expect(try paths(in: fromInspector) == ["review/both.txt", "review/index.txt"])
        try await choose(.unstaged, in: fromInspector)
        #expect(try paths(in: fromInspector) == ["review/both.txt", "review/work.txt", "review/new"])
    }

    @MainActor @Test func emptyStagedFilterClearsTheSelectionAndDiscardsAnOlderPatch() async throws {
        let disk = try TestTree("Atlas/working.txt")
        try await git(["init", "-q"], in: disk.url("Atlas"))
        let snapshot = await status(disk)
        let services = try IndependentEnvironment(git: GitStatusStore(isEnabled: true)).services
        let gate = PreviewReadGate<GitPatch.Result>()
        let viewer = GitChangesController(snapshot: snapshot, folder: "", filter: .all,
                                          clipboard: services.clipboard, preferences: services.preferences) { _, _, version in
            if version == .all { return (try? await gate.read()) ?? .unavailable }
            return .empty
        }
        defer { viewer.stop() }
        _ = viewer.view
        await viewer.listing?.value
        await gate.waitUntilStarted()
        let old = try #require(viewer.request)
        try await choose(.staged, in: viewer)
        gate.finish(.success(.binary))
        await old.value
        #expect(old.isCancelled && viewer.current == nil && viewer.request == nil)
        #expect(try paths(in: viewer).isEmpty)
        let labels = controls(NSTextField.self, in: viewer.view).map(\.stringValue)
        #expect(!labels.contains("working.txt") && !labels.contains(String(localized: "Binary file")))
        try await choose(.unstaged, in: viewer)
        #expect(try paths(in: viewer) == ["working.txt"])
        #expect(viewer.current?.path == "working.txt")
    }
}
