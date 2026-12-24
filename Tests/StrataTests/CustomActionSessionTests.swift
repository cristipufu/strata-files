import AppKit
import Testing
@testable import Strata
@testable import StrataActions
@testable import StrataQueue
@testable import StrataFiles

@MainActor struct CustomActionSessionTests {
    @Test func skippingConfirmationRunsOnlyTheChosenItemsOnce() async throws {
        let tree = try TestTree("a", "ab", "a.txt", "other/a")
        let before = tree.snapshot()
        let owner = try await ActionBrowser(tree.root)
        defer { owner.close() }
        let paths = [tree.url("a"), tree.url("ab")]
        owner.browser.select(paths)
        let original = try owner.item()
        #expect(original.title == "Export…")
        owner.environment.preferences.confirmCustomActions = false
        // A command already offered with an ellipsis still asks.
        owner.browser.runCustomAction(original)
        await owner.settle()
        try #require(owner.sheets.alerts.count == 1 && owner.sheets.alerts.first?.buttons.count == 2)
        owner.sheets.replies.first?(.alertSecondButtonReturn)
        #expect(await owner.recording.calls.isEmpty)

        let direct = try owner.item()
        #expect(direct.title == "Export")
        owner.browser.runCustomAction(direct)
        owner.browser.runCustomAction(direct)
        await owner.settle()
        #expect(owner.sheets.alerts.count == 1)
        #expect(await owner.recording.calls.map(\.arguments) == [paths.map(\.path)])
        #expect(owner.environment.services.transfers.jobs.count == 1)
        #expect(tree.snapshot() == before)
    }

    @Test func aFileReplacedBeforeTheFirstCheckCannotRunWithoutReview() async throws {
        let tree = try TestTree("a", "ab", "a.txt", "other/a")
        let owner = try await ActionBrowser(tree.root)
        defer { owner.close() }
        owner.environment.preferences.confirmCustomActions = false
        let chosen = tree.url("a")
        owner.browser.select([chosen, tree.url("ab")])
        try #require(owner.browser.selectedEntries.first(where: { $0.url == chosen })?.fileNumber != nil)
        let item = try owner.item()
        try FileManager.default.moveItem(at: chosen, to: tree.url("original"))
        try tree.add(["a"])
        let replaced = tree.snapshot()
        owner.browser.runCustomAction(item)
        await owner.settle()
        #expect(owner.environment.services.transfers.jobs.isEmpty)
        #expect(await owner.recording.calls.isEmpty)
        #expect(tree.snapshot() == replaced)
    }

    @Test(arguments: [false, true])
    func skippingConfirmationStillRejectsAReplacementBeforeLaunch(_ reenable: Bool) async throws {
        let tree = try TestTree("folder/a", "folder/ab", "other/a")
        let held = HeldProgress<Int, CustomAction.Tool>()
        let targets = ActionTargets(inspect: { _ in await held.read { _ in } }, shortcuts: { [] })
        let owner = try await ActionBrowser(tree.url("folder"), targets: targets)
        defer { owner.close() }
        owner.environment.preferences.confirmCustomActions = false
        let task = try owner.request([tree.url("folder/a"), tree.url("folder/ab")])
        await held.started(1)
        await held.finish(0, with: ActionFixtures.tool)
        await held.started(2)
        // The files still match the listing, but a different directory now holds them.
        try FileManager.default.moveItem(at: tree.url("folder"), to: tree.url("original"))
        try tree.add(["folder/"])
        for name in ["a", "ab"] {
            try FileManager.default.moveItem(at: tree.url("original/" + name), to: tree.url("folder/" + name))
        }
        owner.environment.preferences.confirmCustomActions = reenable
        let replaced = tree.snapshot()
        await held.finish(1, with: ActionFixtures.tool)
        await task.value
        #expect(owner.sheets.alerts.count == 1 && owner.sheets.alerts.first?.buttons.count == 1)
        #expect(owner.environment.services.transfers.jobs.isEmpty)
        #expect(await owner.recording.calls.isEmpty)
        #expect(tree.snapshot() == replaced)
    }

    @Test func enablingConfirmationDuringTheFinalCheckRequiresReview() async throws {
        let tree = try TestTree("a")
        let held = HeldProgress<Int, CustomAction.Tool>()
        let targets = ActionTargets(inspect: { _ in await held.read { _ in } }, shortcuts: { [] })
        let owner = try await ActionBrowser(tree.root, targets: targets)
        defer { owner.close() }
        owner.environment.preferences.confirmCustomActions = false
        let task = try owner.request([tree.url("a")])
        await held.started(1)
        await held.finish(0, with: ActionFixtures.tool)
        await held.started(2)
        owner.environment.preferences.confirmCustomActions = true
        await held.finish(1, with: ActionFixtures.tool)
        await task.value
        #expect(owner.sheets.alerts.first?.buttons.count == 2)
        owner.sheets.replies.first?(.alertSecondButtonReturn)
        #expect(owner.environment.services.transfers.jobs.isEmpty)
        #expect(await owner.recording.calls.isEmpty)
        #expect(tree.snapshot() == ["a"])
    }

    @Test func theRealRunnerReceivesExactlyTheItemsInTheNativeReview() async throws {
        let names = ["a.txt", "a & b.txt", "a\nb.txt", "Cafe\u{301}.txt"]
        let tree = try TestTree(names + ["a.txt.bak", "ab.txt", "other/a.txt"])
        let program = tree.url("Report Inputs")
        try Data("#!/bin/sh\nprintf '<%s>\\n' \"$@\"\n".utf8).write(to: program)
        try #require(chmod(program.path, 0o700) == 0)
        let before = tree.snapshot()
        let targets = ActionTargets(inspect: ActionTargets.system.inspect, shortcuts: { [] })
        let selected = try await targets.inspect(program)
        let action = ActionFixtures.action("Report", scope: .files, extensions: ["txt"], target: .tool(selected))
        let owner = try await ActionBrowser(tree.root, actions: [action], targets: targets, runner: .system)
        defer { owner.close() }
        let paths = names.map(tree.url)
        let reply = try await owner.review(paths)
        let ordered = owner.browser.selectedURLs.map(\.path)
        #expect(ordered.map(FilePathKey.init).sorted() == paths.map { FilePathKey($0.path) }.sorted())
        let alert = try #require(owner.sheets.alerts.first)
        let text = try #require((alert.accessoryView as? NSScrollView)?.documentView as? NSTextView)
        for (index, path) in ordered.enumerated() {
            #expect(text.string.contains("\(index + 1). " + CustomAction.displayPath(path)))
        }
        #expect(!text.string.contains("a\nb.txt"))
        #expect(owner.environment.services.transfers.jobs.isEmpty)
        reply(.alertFirstButtonReturn)
        await owner.settle()
        let jobs = owner.environment.services.transfers.jobs
        let result = try #require(jobs.first as? CustomActionJob)
        #expect(jobs.count == 1 && result.state == .finished)
        let output = try #require(result.details)
        #expect(output.utf8.elementsEqual(ordered.map { "<\($0)>\n" }.joined().utf8))
        #expect(tree.snapshot() == before)
    }

    @Test func onlyOneAffirmativeReplyCanLaunchTheCompleteReviewedSelection() async throws {
        let tree = try TestTree("a.txt", "a.txt.bak", "ab.txt", "other/a.txt")
        let before = tree.snapshot()
        let owner = try await ActionBrowser(tree.root)
        defer { owner.close() }
        let paths = [tree.url("a.txt"), tree.url("ab.txt")]
        let reply = try await owner.review(paths)
        let alert = try #require(owner.sheets.alerts.first)
        #expect(owner.sheets.window === owner.controller.window)
        #expect(alert.buttons.first?.keyEquivalent == "" && alert.buttons.last?.keyEquivalent == "\r")
        let text = try #require((alert.accessoryView as? NSScrollView)?.documentView as? NSTextView)
        #expect(text.string.contains(ActionFixtures.tool.path))
        #expect(text.string.contains("1. " + paths[0].path))
        #expect(text.string.contains("2. " + paths[1].path))
        #expect(!text.string.contains(".bak") && !text.string.contains("other/a.txt"))
        #expect(await owner.recording.calls.isEmpty)
        reply(.alertFirstButtonReturn)
        reply(.alertFirstButtonReturn)
        reply(.alertSecondButtonReturn)
        await owner.settle()
        let calls = await owner.recording.calls
        #expect(calls.map(\.arguments) == [paths.map(\.path)])
        #expect(owner.environment.services.transfers.jobs.count == 1)
        #expect(tree.snapshot() == before)
    }

    @Test func aReplacedItemOrParentCannotInheritApprovalEvenWhenAllPathsStillExist() async throws {
        for parent in [false, true] {
            let tree = try TestTree("folder/a", "folder/ab", "folder/a.txt", "sibling/a")
            let owner = try await ActionBrowser(tree.url("folder"))
            defer { owner.close() }
            let reply = try await owner.review([tree.url("folder/a")])
            let fm = FileManager.default
            if parent {
                try fm.moveItem(at: tree.url("folder"), to: tree.url("before"))
                try tree.add(["folder/"])
                try fm.moveItem(at: tree.url("before/a"), to: tree.url("folder/a"))
            } else {
                try fm.moveItem(at: tree.url("folder/a"), to: tree.url("before"))
                try tree.add(["folder/a"])
            }
            let afterReplacement = tree.snapshot()
            reply(.alertFirstButtonReturn)
            await owner.settle()
            #expect(await owner.recording.calls.isEmpty)
            #expect(owner.environment.services.transfers.jobs.isEmpty)
            #expect(tree.snapshot() == afterReplacement)
        }
    }

    @Test func menuAndApprovalExpireWhenTheSelectionOrVisitChangesAndReturns() async throws {
        let tree = try TestTree("one/a", "one/ab", "two/a")
        let before = tree.snapshot()
        let owner = try await ActionBrowser(tree.url("one"))
        defer { owner.close() }
        let browser = owner.browser
        let paths = [tree.url("one/a")]
        browser.select(paths)
        let item = try owner.item()
        browser.select([tree.url("one/ab")])
        browser.select(paths)
        #expect(!browser.validateMenuItem(item))
        browser.runCustomAction(item)
        #expect(browser.actionSession.task == nil)
        let first = try await owner.review(paths)
        browser.select([tree.url("one/ab")])
        browser.select(paths)
        first(.alertFirstButtonReturn)
        await owner.settle()
        let second = try await owner.review(paths)
        browser.load(tree.url("two"))
        await browser.directoryReads.task?.value
        browser.load(tree.url("one"), selection: paths)
        await browser.directoryReads.task?.value
        second(.alertFirstButtonReturn)
        await owner.settle()
        let third = try await owner.review(paths)
        browser.setMode(.grid, remember: false)
        browser.setMode(.list, remember: false)
        third(.alertFirstButtonReturn)
        await owner.settle()
        #expect(await owner.recording.calls.isEmpty)
        #expect(tree.snapshot() == before)
    }

    @Test func cancellationAndSupersededRepliesNeverBecomeApprovals() async throws {
        let tree = try TestTree("a", "ab")
        let owner = try await ActionBrowser(tree.root)
        defer { owner.close() }
        let first = try await owner.review([tree.url("a")])
        let second = try await owner.review([tree.url("ab")])
        first(.alertFirstButtonReturn)
        second(.alertSecondButtonReturn)
        second(.alertFirstButtonReturn)
        await owner.settle()
        #expect(await owner.recording.calls.isEmpty)
        let third = try await owner.review([tree.url("a")])
        let snapshot = try #require(owner.store.available)
        let id = try #require(snapshot.actions.first?.id)
        try await owner.store.save([ActionFixtures.action("Changed", id: id)], replacing: snapshot)
        third(.alertFirstButtonReturn)
        await owner.settle()
        let fourth = try await owner.review([tree.url("ab")])
        owner.controller.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: owner.controller.window))
        fourth(.alertFirstButtonReturn)
        await owner.settle()
        #expect(await owner.recording.calls.isEmpty)
        #expect(tree.snapshot() == ["a", "ab"])
    }

    @Test func aLateToolLookupCannotOverwriteANewerRequestOrKeepAClosedPaneRunning() async throws {
        let held = HeldProgress<Int, CustomAction.Tool>()
        let targets = ActionTargets(inspect: { _ in await held.read { _ in } }, shortcuts: { [] })
        let tree = try TestTree("a", "b")
        let owner = try await ActionBrowser(tree.root, targets: targets)
        defer { owner.close() }
        let older = try owner.request([tree.url("a")])
        await held.started(1)
        let newer = try owner.request([tree.url("b")])
        await held.started(2)
        await held.finish(1, with: ActionFixtures.tool)
        await newer.value
        await held.finish(0, with: ActionFixtures.tool)
        await older.value
        #expect(older.isCancelled && owner.sheets.alerts.count == 1)
        let reply = try #require(owner.sheets.replies.last)
        reply(.alertFirstButtonReturn)
        let check = try #require(owner.browser.actionSession.task)
        await held.started(3)
        owner.browser.stopBackgroundWork()
        await held.finish(2, with: ActionFixtures.tool)
        await check.value
        #expect(check.isCancelled && owner.browser.actionSession.task == nil)
        #expect(await owner.recording.calls.isEmpty)
        #expect(tree.snapshot() == ["a", "b"])
    }

    @Test func removingAnActionWhileItsToolIsBeingReadDropsEvenAFailure() async throws {
        let tree = try TestTree("a", "ab")
        let gate = PreviewReadGate<CustomAction.Tool>()
        let targets = ActionTargets(inspect: { _ in try await gate.read() }, shortcuts: { [] })
        let owner = try await ActionBrowser(tree.root, targets: targets)
        defer { owner.close() }
        let catalog = try #require(owner.store.available)
        let task = try owner.request([tree.url("a")])
        await gate.waitUntilStarted()
        try await owner.store.save([], replacing: catalog)
        #expect(task.isCancelled)
        #expect(owner.browser.actionSession.task == nil)
        gate.finish(.failure(ActionError.missingTool))
        await task.value
        #expect(owner.sheets.alerts.isEmpty)
        #expect(owner.browser.actionSession.task == nil)
        #expect(owner.environment.services.transfers.jobs.isEmpty)
        #expect(await owner.recording.calls.isEmpty)
        #expect(tree.snapshot() == ["a", "ab"])
    }

    @Test func anEditWithdrawsAnOpenReviewBeforeAnyReply() async throws {
        let tree = try TestTree("chosen", "sibling")
        let owner = try await ActionBrowser(tree.root)
        defer { owner.close() }
        let reply = try await owner.review([tree.url("chosen")])
        let catalog = try #require(owner.store.available)
        try await owner.store.save([], replacing: catalog)
        reply(.alertFirstButtonReturn)
        #expect(owner.browser.actionSession.task == nil)
        await owner.settle()
        #expect(owner.environment.services.transfers.jobs.isEmpty)
        #expect(await owner.recording.calls.isEmpty)
        #expect(tree.snapshot() == ["chosen", "sibling"])
    }

    @Test func onlyTheOriginalResultsReceiveAnActionCompletion() async throws {
        let tree = try TestTree("chosen.txt", "sibling.txt")
        for leave in [false, true] {
            let gate = PreviewReadGate<ActionReport>()
            let owner = try await ActionBrowser(tree.root, runner: ActionRunner { _ in try await gate.read() })
            defer { owner.close() }
            let entries = [ActionFixtures.entry(tree.url("chosen.txt")), ActionFixtures.entry(tree.url("sibling.txt"))]
            let browser = owner.browser
            var refreshes = 0
            browser.refreshResults = { refreshes += 1 }
            browser.showResults(entries, total: entries.count)
            let reply = try await owner.review([tree.url("chosen.txt")])
            reply(.alertFirstButtonReturn)
            await owner.browser.actionSession.task?.value
            try #require(owner.environment.services.transfers.jobs.count == 1)
            await gate.waitUntilStarted()
            if leave {
                browser.load(tree.root)
                await browser.directoryReads.task?.value
                browser.showResults(entries, total: entries.count)
            }
            browser.select([tree.url("sibling.txt")])
            gate.finish(.success(ActionReport(failure: .exit(1))))
            await owner.settle()
            #expect(refreshes == (leave ? 0 : 1))
            #expect(browser.selectedURLs.map(\.lastPathComponent) == ["sibling.txt"])
        }
        #expect(tree.snapshot() == ["chosen.txt", "sibling.txt"])
    }

    @Test func aRenamedShortcutShowsItsCurrentNameAndRunsOnlyItsOwnIdentifier() async throws {
        let tree = try TestTree("a.png", "another.png", "a.pdf")
        let before = tree.snapshot()
        let original = CustomAction.Shortcut(id: UUID(), name: "Resize")
        let renamed = CustomAction.Shortcut(id: original.id, name: "Resize Images")
        let other = CustomAction.Shortcut(id: UUID(), name: original.name)
        let targets = ActionTargets(inspect: ActionTargets.unavailable.inspect, shortcuts: { [other, renamed] })
        let resize = ActionFixtures.action("Scale", scope: .files, extensions: ["png"], target: .shortcut(original))
        let owner = try await ActionBrowser(tree.root, actions: [resize], targets: targets)
        defer { owner.close() }
        let inputs = [tree.url("a.png"), tree.url("another.png")]
        let reply = try await owner.review(inputs)
        let alert = try #require(owner.sheets.alerts.first)
        let text = try #require((alert.accessoryView as? NSScrollView)?.documentView as? NSTextView)
        #expect(text.string.contains(renamed.name) && text.string.contains(original.id.uuidString))
        #expect(!text.string.contains(other.id.uuidString))
        reply(.alertFirstButtonReturn)
        await owner.settle()
        let calls = await owner.recording.calls
        #expect(calls.map(\.executable) == ["/usr/bin/shortcuts"])
        #expect(calls.map(\.arguments) == [["run", original.id.uuidString, "--input-path"] + inputs.map(\.path)])
        #expect(tree.snapshot() == before)
    }

    @Test func changedProgramDuringReviewAndChangedCatalogBeforeHandoffFailClosed() async throws {
        let tree = try TestTree("a")
        let held = HeldProgress<Int, CustomAction.Tool>()
        let targets = ActionTargets(inspect: { _ in await held.read { _ in } }, shortcuts: { [] })
        let owner = try await ActionBrowser(tree.root, targets: targets)
        defer { owner.close() }
        for index in 0..<2 {
            let task = try owner.request([tree.url("a")])
            await held.started(index * 2 + 1)
            await held.finish(index * 2, with: ActionFixtures.tool)
            await task.value
            let reply = try #require(owner.sheets.replies.last)
            reply(.alertFirstButtonReturn)
            let checking = try #require(owner.browser.actionSession.task)
            await held.started(index * 2 + 2)
            let old = ActionFixtures.tool
            var result = CustomAction.Tool(path: old.path, resolvedPath: old.resolvedPath, digest: Data(repeating: 3, count: 32))
            if index == 1 {
                let snapshot = try #require(owner.store.available)
                _ = try await ActionRepository(storage: owner.environment.storage).save([], replacing: snapshot.revision)
                result = old
            }
            await held.finish(index * 2 + 1, with: result)
            await checking.value
            #expect(owner.sheets.alerts.last?.buttons.count != 2)
        }
        #expect(await owner.recording.calls.isEmpty)
        #expect(owner.environment.services.transfers.jobs.isEmpty)
        #expect(tree.snapshot() == ["a"])
    }

    @Test func theQueueKeepsApprovedWorkAfterWindowClosure() async throws {
        let tree = try TestTree("a")
        let gate = PreviewReadGate<ActionReport>()
        let runner = ActionRunner { _ in try await gate.read() }
        let owner = try await ActionBrowser(tree.root, runner: runner)
        let reply = try await owner.review([tree.url("a")])
        reply(.alertFirstButtonReturn)
        await owner.browser.actionSession.task?.value
        let job = try #require(owner.environment.services.transfers.jobs.first as? CustomActionJob)
        await gate.waitUntilStarted()
        owner.close()
        gate.finish(.success(ActionReport(details: "kept")))
        await job.finished()
        #expect(job.state == .finished && job.details == "kept")
        #expect(job.onFinish == nil && job.onChange == nil)
        #expect(tree.snapshot() == ["a"])
    }
}
