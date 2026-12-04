import AppKit
import Testing
@testable import Strata
@testable import StrataDev
@testable import StrataModel

struct GitChangesTests {
    @MainActor func controls<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        ([view as? T].compactMap { $0 }) + view.subviews.flatMap { controls(type, in: $0) }
    }

    func git(_ args: [String], in root: URL) async throws {
        let options = ["-c", "user.name=Strata Tests", "-c", "user.email=tests@example.invalid", "-c", "commit.gpgsign=false"]
        let result = await GitRunner.run(options + args, in: root, timeout: 10)
        try #require(result.succeeded, Comment(rawValue: result.errorOutput))
    }

    func status(_ tree: TestTree) async -> GitStatusSnapshot {
        let root = tree.url("Atlas").lexicallyStandardized
        return await GitStatusLoader.load(GitRepository(root: root, gitDirectory: root.appending(path: ".git"), isLinked: false, isWorktree: false),
                                          mode: .matching, timeout: 10)
    }

    func write(_ text: String, to path: String, in tree: TestTree) throws {
        try Data(text.utf8).write(to: tree.url("Atlas/" + path))
    }

    func patch(_ result: GitPatch.Result) throws -> GitPatch {
        guard case .patch(let patch) = result else { throw IssueError.expectedPatch }
        return patch
    }
    private enum IssueError: Error { case expectedPatch }

    @Test func stagedUnstagedAndCombinedReadOnlyChanges() async throws {
        let tree = try TestTree("Atlas/literal[1].txt", "Atlas/literal1.txt", "Atlas/deleted.txt")
        let root = tree.url("Atlas"), path = "literal[1].txt"
        try await git(["init", "-q"], in: root)
        try write("base\n", to: path, in: tree)
        try await git(["add", "."], in: root)
        var snapshot = await status(tree)
        var entry = try #require(snapshot.entries[path])
        let unborn = try patch(await GitFileChanges.read(entry, in: snapshot, version: .all))
        #expect(unborn.lines.contains { $0.text == "base" && $0.new == 1 })
        try await git(["commit", "-qm", "base"], in: root)
        try write("staged\n", to: path, in: tree)
        try await git(["--literal-pathspecs", "add", "--", path], in: root)
        try write("working\n", to: path, in: tree)
        try write("different sibling\n", to: "literal1.txt", in: tree)
        try FileManager.default.removeItem(at: root.appending(path: "deleted.txt"))
        snapshot = await status(tree)
        entry = try #require(snapshot.entries[path])
        for (version, old, new) in [(GitDiffVersion.all, "base", "working"), (.staged, "base", "staged"), (.unstaged, "staged", "working")] {
            let diff = try patch(await GitFileChanges.read(entry, in: snapshot, version: version))
            #expect(diff.lines.filter { $0.kind == .removed }.map(\.text) == [old])
            #expect(diff.lines.filter { $0.kind == .added }.map(\.text) == [new])
        }
        let deleted = try #require(await GitChangesFilter.state(.deleted).entries(in: snapshot, below: "", version: .all).first)
        #expect(try await patch(GitFileChanges.read(deleted, in: snapshot, version: .all)).deletions == 1)
        #expect(tree.text("Atlas/" + path) == "working\n")
    }

    @Test func untrackedBinaryEmptyAndLongFiles() async throws {
        let tree = try TestTree("Atlas/dir/new.txt", "Atlas/data.bin", "Atlas/empty.txt", "Atlas/link -> Atlas/data.bin")
        let root = tree.url("Atlas")
        try await git(["init", "-q"], in: root)
        try Data([0, 3]).write(to: tree.url("Atlas/data.bin"))
        try Data().write(to: tree.url("Atlas/empty.txt"))
        let snapshot = await status(tree)
        let entry = try #require(snapshot.change(forFile: root.appending(path: "dir/new.txt")))
        let dir = try #require(snapshot.entries["dir"])
        guard case .files(let nested) = await GitFileChanges.untrackedFiles(in: dir, snapshot: snapshot) else {
            Issue.record("The Inspector must open an untracked folder"); return
        }
        #expect(nested.map(\.path) == ["dir/new.txt"])
        let added = try patch(await GitFileChanges.read(entry, in: snapshot, version: .all))
        #expect(added.additions == 1)
        for (name, expected) in [("data.bin", "binary"), ("empty.txt", "empty"), ("link", "unavailable")] {
            let entry = try #require(snapshot.entries[name])
            let result = await GitFileChanges.read(entry, in: snapshot, version: .all)
            switch (result, expected) {
            case (.binary, "binary"), (.emptyFile, "empty"), (.unavailable, "unavailable"): break
            default: Issue.record("Unexpected diff for \(name)")
            }
        }
        if case .tooLarge = GitPatch.addedFile(Data(repeating: 65, count: 5000)) {} else { Issue.record("Long line was accepted") }
        let invalid = Data("@@ -9223372036854775807 +1 @@\n-x\n+y\n".utf8)
        if case .unavailable = GitPatch.parse(invalid) {} else { Issue.record("Invalid coordinates were accepted") }
    }

    @Test func renamesKeepTheirOldNameAndConflictsCompareAgainstHead() async throws {
        let tree = try TestTree("Atlas/old.txt", "Atlas/conflict.txt")
        let root = tree.url("Atlas")
        try await git(["init", "-q", "-b", "trunk"], in: root)
        try await git(["add", "."], in: root)
        try await git(["commit", "-qm", "base"], in: root)
        try await git(["mv", "old.txt", "new.txt"], in: root)
        var snapshot = await status(tree)
        let renamed = try #require(snapshot.entries["new.txt"])
        let rename = try patch(await GitFileChanges.read(renamed, in: snapshot, version: .all))
        #expect(rename.lines.contains { $0.text == "rename from old.txt" })
        #expect(rename.lines.contains { $0.text == "rename to new.txt" })
        try await git(["commit", "-qm", "rename"], in: root)
        try await git(["switch", "-qc", "alternate"], in: root)
        try write("theirs", to: "conflict.txt", in: tree)
        try await git(["commit", "-qam", "alternate"], in: root)
        try await git(["switch", "-q", "trunk"], in: root)
        try write("ours", to: "conflict.txt", in: tree)
        try await git(["commit", "-qam", "trunk"], in: root)
        let merge = await GitRunner.run(["-c", "user.name=Tests", "-c", "user.email=t@example.invalid",
                                        "merge", "--no-edit", "alternate"], in: root, timeout: 10)
        try #require(merge.exitCode == 1)
        snapshot = await status(tree)
        let conflict = try #require(snapshot.entries["conflict.txt"])
        #expect(conflict.kind == .conflicted)
        let diff = try patch(await GitFileChanges.read(conflict, in: snapshot, version: .all))
        #expect(diff.lines.contains { $0.text.contains("<<<<<<<") })
        if case .conflict = await GitFileChanges.read(conflict, in: snapshot, version: .staged) {} else {
            Issue.record("An unresolved index has no single staged version")
        }
    }

    @MainActor @Test func replacedAndClosedViewersDiscardLateReads() async throws {
        let tree = try TestTree("Atlas/a.txt", "Atlas/b.txt")
        try await git(["init", "-q"], in: tree.url("Atlas"))
        let snapshot = await status(tree)
        let a = try #require(snapshot.entries["a.txt"]), b = try #require(snapshot.entries["b.txt"])
        let first = PreviewReadGate<GitPatch.Result>(), second = PreviewReadGate<GitPatch.Result>()
        var sheet: GitChangesController? = GitChangesController(snapshot: snapshot, folder: "", filter: .all, initial: a,
                clipboard: Clipboard(pasteboard: NSPasteboard.withUniqueName(), notifications: NotificationCenter()), preferences: try Prefs.isolated()) { entry, _, _ in
            (try? await (entry.path == a.path ? first : second).read()) ?? .unavailable
        }
        weak let owner = sheet
        _ = sheet?.view
        await sheet?.listing?.value
        await first.waitUntilStarted()
        let old = sheet?.request
        sheet?.display(b)
        let newest = sheet?.request
        await second.waitUntilStarted()
        await first.waitUntilCancelled()
        first.finish(.success(.binary))
        await old?.value
        #expect(sheet?.current?.path == b.path && sheet?.request != nil)
        sheet = nil
        #expect(owner == nil)
        await second.waitUntilCancelled()
        second.finish(.success(.empty))
        await newest?.value
    }

    @MainActor @Test func menuAndPaletteKeepTheirCapturedFile() async throws {
        let tree = try TestTree("Atlas/one.txt", "Atlas/two.txt")
        let root = tree.url("Atlas")
        try await git(["init", "-q"], in: root)
        let store = GitStatusStore(isEnabled: true)
        let environment = try IndependentEnvironment(git: store)
        let window = BrowserWindowController(location: root, services: environment.services)
        defer { window.window?.close() }
        let browser = window.browser
        await browser.directoryReads.task?.value
        let observation = await store.observe(root)
        defer { withExtendedLifetime(observation) {} }
        let repository = try #require(await store.repositoryFound(containing: root))
        _ = await store.status(of: repository)
        browser.select([tree.url("Atlas/one.txt")])
        let item = StrataCommand.showGitChanges.menuItem()
        #expect(window.validateMenuItem(item))
        let captured = try #require(browser.makeContextMenu().items.first { $0.action == item.action })
        let palette = try #require(window.paletteCommand(.showGitChanges))
        browser.select([tree.url("Atlas/two.txt")])
        #expect(!window.canShowGitChanges(captured))
        palette.run()
        #expect(environment.services.gitChanges.count == 0)
        store.isEnabled = false
        #expect(!window.validateMenuItem(item))
    }

    @MainActor @Test func nativeGitViewerDisplaysARealPatch() async throws {
        let tree = try TestTree("Atlas/Sources/RetryPolicy.swift", "Atlas/Sources/NetworkClient.swift", "Atlas/Tests/RetryPolicyTests.swift")
        let root = tree.url("Atlas"), path = "Sources/RetryPolicy.swift"
        let old = """
        import Foundation

        struct RetryPolicy {
            let maximumAttempts: Int
            let baseDelay: Duration

            func delay(after attempt: Int) -> Duration {
                guard attempt > 0 else { return .zero }
                return baseDelay * attempt
            }
        }

        """
        try write(old, to: path, in: tree)
        try await git(["init", "-q", "-b", "feature/retry-policy"], in: root)
        try await git(["add", "."], in: root)
        try await git(["commit", "-qm", "initial"], in: root)
        let new = old.replacingOccurrences(of: "return baseDelay * attempt",
            with: "let exponent = min(attempt - 1, 6)\n        let multiplier = 1 << exponent\n        return baseDelay * multiplier")
        try write(new, to: path, in: tree)
        try write("updated\n", to: "Sources/NetworkClient.swift", in: tree)
        try write("coverage\n", to: "Tests/RetryPolicyTests.swift", in: tree)
        let snapshot = await status(tree)
        let entry = try #require(snapshot.entries[path])
        let controller = GitChangesController(snapshot: snapshot, folder: "", filter: .all, initial: entry,
                                             clipboard: Clipboard(pasteboard: NSPasteboard.withUniqueName(), notifications: NotificationCenter()), preferences: try Prefs.isolated())
        let window = NSWindow(contentViewController: controller)
        defer { window.contentViewController = nil }
        _ = controller.view
        await controller.listing?.value
        await controller.request?.value
        #expect(controller.current?.path == path)
        let view = controller.view
        let stats = controls(NSTextField.self, in: view)
        #expect(stats.contains { $0.stringValue == "+3  −1" })
        if let location = ProcessInfo.processInfo.environment["STRATA_GIT_DIFF_PREVIEW"] {
            let light = URL(fileURLWithPath: location)
            let dark = light.deletingPathExtension().appendingPathExtension("dark.png")
            for (appearance, destination) in [(NSAppearance.Name.aqua, light), (.darkAqua, dark)] {
                view.appearance = NSAppearance(named: appearance)
                view.layoutSubtreeIfNeeded()
                view.displayIfNeeded()
                let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: rep)
                let cg = try #require(rep.cgImage)
                let canvas = try #require(CGContext(data: nil, width: cg.width, height: cg.height, bitsPerComponent: 8,
                    bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
                let bounds = CGRect(x: 0, y: 0, width: cg.width, height: cg.height)
                canvas.setFillColor(gray: appearance == .aqua ? 0.96 : 0.16, alpha: 1)
                canvas.fill(bounds)
                canvas.draw(cg, in: bounds)
                let bitmap = NSBitmapImageRep(cgImage: try #require(canvas.makeImage()))
                try #require(bitmap.representation(using: .png, properties: [:])).write(to: destination)
            }
        }
    }
}
