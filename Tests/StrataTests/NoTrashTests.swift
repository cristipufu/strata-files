import AppKit
import Testing
@testable import Strata
@testable import StrataFiles
@testable import StrataModel

@MainActor struct NoTrashTests {
    private func onDisk(_ fileSystem: String = "APFS", _ test: (ScratchVolume) async throws -> Void) async throws {
        let volume = try await ScratchVolume.make(fileSystem: fileSystem)
        do {
            try await test(volume)
        } catch {
            await volume.eject()
            throw error
        }
        await volume.eject()
    }

    private func trashFailure(_ code: CocoaError.Code = .fileWriteUnknown, status: Int = Int(errFSNotAFolder),
                              domain: String = NSOSStatusErrorDomain) -> CocoaError {
        CocoaError(code, userInfo: [NSUnderlyingErrorKey: NSError(domain: domain, code: status)])
    }

    @Test func otherTrashFailuresAreNotAnExcuseToDelete() async throws {
        try await onDisk { volume in
            let item = volume.url("chosen")
            try Data().write(to: item)
            try Data().write(to: volume.url(".Trashes"))
            #expect(FileOps.NoTrash.explains(trashFailure(), for: item))
            #expect(!FileOps.NoTrash.explains(CocoaError(.fileWriteUnknown), for: item))
            #expect(!FileOps.NoTrash.explains(trashFailure(status: Int(errFSNotAFolder) + 1), for: item))
            #expect(!FileOps.NoTrash.explains(trashFailure(domain: NSPOSIXErrorDomain), for: item))
            for code in [CocoaError.Code.fileWriteNoPermission, .fileReadNoPermission, .fileWriteVolumeReadOnly, .userCancelled,
                         .fileNoSuchFile, .fileWriteFileExists, .fileWriteOutOfSpace] {
                #expect(!FileOps.NoTrash.explains(trashFailure(code), for: item))
            }
        }
    }

    @Test func onlyARegularFileAtTheDisksTrashPathExplainsANotFolderError() async throws {
        let other = try TestTree("target")
        try await onDisk { volume in
            let manager = FileManager.default
            let folder = volume.url("folder"), link = volume.url("folder/link")
            let marker = volume.url(".Trashes")
            try manager.createDirectory(at: folder, withIntermediateDirectories: false)
            try manager.createSymbolicLink(at: link, withDestinationURL: other.url("target"))
            try Data().write(to: volume.url("folder/.Trashes"))
            #expect(FileOps.NoTrash.explains(CocoaError(.featureUnsupported), for: link))
            #expect(!FileOps.NoTrash.explains(trashFailure(), for: link))
            try manager.createDirectory(at: marker, withIntermediateDirectories: false)
            #expect(!FileOps.NoTrash.explains(trashFailure(), for: link))
            try manager.moveItem(at: marker, to: volume.url("directory"))
            try manager.createSymbolicLink(at: marker, withDestinationURL: other.url("target"))
            #expect(!FileOps.NoTrash.explains(trashFailure(), for: link))
            try manager.moveItem(at: marker, to: volume.url("link"))
            try Data().write(to: marker)
            #expect(FileOps.NoTrash.explains(trashFailure(), for: link))
            #expect(!FileOps.NoTrash.explains(trashFailure(), for: other.url("target")))
        }
        #expect(other.snapshot() == ["target"])
    }

    @Test(arguments: ["APFS", "MS-DOS FAT32"])
    func aFileWhereTheTrashFolderBelongsOffersDeleteImmediatelyAndChangesNothing(_ format: String) async throws {
        let environment = try IndependentEnvironment(), undo = UndoManager()
        let files = environment.services.files
        try await onDisk(format) { volume in
            let marker = volume.url(".Trashes")
            let chosen = volume.url("chosen.txt"), sibling = volume.url("chosen.txt.bak")
            try Data("1234".utf8).write(to: marker)
            try Data("a".utf8).write(to: chosen)
            try Data("b".utf8).write(to: sibling)
            let stopped = try await #require(throws: FileOps.NoTrash.self) {
                try await files.trash([chosen], undo: undo)
            }
            #expect(stopped.urls == [chosen])
            var questions = 0
            await Deletion.confirm(.noTrash(stopped), in: nil, files: files, canAsk: { true }, present: { alert, _, answer in
                questions += 1
                #expect(alert.messageText.contains(chosen.lastPathComponent))
                #expect(alert.buttons.first?.hasDestructiveAction == true && alert.buttons.first?.keyEquivalent == "")
                #expect(alert.buttons.last?.keyEquivalent == "\r")
                answer(.alertSecondButtonReturn)
            }) { Issue.record("Cancel cannot delete anything") }.value
            #expect(questions == 1)
            let result = await FileOps.trashForUndo([chosen, sibling], owns: { $0 == chosen }, copies: files.copies)
            #expect(result.moved.isEmpty && result.identities.isEmpty)
            #expect((result.failure as? FileOps.NoTrash)?.urls == [chosen])
            #expect(files.history.entries.isEmpty && !undo.canUndo)
            #expect(try Data(contentsOf: chosen) == Data("a".utf8))
            #expect(try Data(contentsOf: sibling) == Data("b".utf8))
            #expect(try Data(contentsOf: marker) == Data("1234".utf8))
        }
        withExtendedLifetime(environment) {}
    }

    @Test(arguments: ["APFS", "ExFAT", "MS-DOS FAT32"])
    func aMountedDiskKeepsItsOwnTrashAndHistoryCanUndoTheFallback(_ format: String) async throws {
        let environment = try IndependentEnvironment()
        let files = environment.services.files
        try await onDisk(format) { volume in
            let bin = volume.url(".Trashes/\(getuid())")
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let chosen = volume.url("chosen.txt"), sibling = volume.url("chosen.txt.bak")
            let parked = bin.appending(path: "chosen.txt")
            let selected = Data("selected".utf8), untouched = Data("sibling".utf8)
            try selected.write(to: chosen)
            try untouched.write(to: sibling)
            let original = try #require(FileIdentity.read(chosen.path))
            try await FileOps.trashInBackground([chosen], undo: nil, copies: files.copies, history: files.history, move: { _ in
                throw CocoaError(.fileWriteNoPermission)
            })
            #expect(FileIdentity.read(parked.path) == original && FileIdentity.read(chosen.path) == nil)
            #expect(try Data(contentsOf: sibling) == untouched)
            let saved = OperationLog(storage: environment.storage, copies: files.copies)
            let entry = try #require(saved.entries.first)
            try #require(await saved.canUndo(entry))
            try await saved.undo(entry, undoManager: nil)
            #expect(try Data(contentsOf: chosen) == selected)
            #expect(try Data(contentsOf: sibling) == untouched)
            #expect(FileIdentity.read(parked.path) == nil)
        }
    }

    @Test func aMixedBatchOffersOnlyTheFailuresAndCanUndoOnlyWhatMoved() async throws {
        let tree = try TestTree("chosen.txt", "chosen.txt.bak", "other/chosen.txt")
        let environment = try IndependentEnvironment(), undo = UndoManager()
        let files = environment.services.files
        defer { tree.removeFromTrash(history: files.history) }
        let local = tree.url("chosen.txt")
        try await onDisk { volume in
            let stuck = volume.url("chosen.txt"), sibling = volume.url("chosen.txt.bak")
            try Data().write(to: volume.url(".Trashes"))
            try Data("stuck".utf8).write(to: stuck)
            try Data("safe".utf8).write(to: sibling)
            undo.groupsByEvent = false
            undo.beginUndoGrouping()
            let stopped = try await #require(throws: FileOps.NoTrash.self) {
                try await files.trash([stuck, local, stuck], undo: undo)
            }
            undo.endUndoGrouping()
            let plan = await Deletion.plan(.noTrash(stopped), copies: files.copies)
            try #require(plan.candidates == [stuck] && plan.refused.isEmpty)
            try #require(files.history.entries.count == 1 && undo.canUndo)
            #expect(files.history.entries.first?.moves.map(\.from) == [local.path])
            #expect(tree.snapshot() == ["chosen.txt.bak", "other/", "other/chosen.txt"])
            undo.undo()
            await FileOps.undoWork?.value
            #expect(try Data(contentsOf: stuck) == Data("stuck".utf8))
            #expect(try Data(contentsOf: sibling) == Data("safe".utf8))
        }
        #expect(tree.text("chosen.txt") == "chosen.txt")
        #expect(tree.snapshot() == ["chosen.txt", "chosen.txt.bak", "other/", "other/chosen.txt"])
    }

    @Test(arguments: [false, true])
    func approvalDeletesOnlyTheOriginalItemAndReportsReplacementsToItsOwnWindow(replaced: Bool) async throws {
        let tree = try TestTree("chosen.txt", "chosen.txt.bak", "other/selected", "other/chosen.txt")
        let windows = RecordingWindows()
        let environment = try IndependentEnvironment(windows: windows.boundary)
        let owner = try windows.open(tree.root, services: environment.services)
        defer { windows.detach() }
        await owner.browser.directoryReads.task?.value
        let item = tree.url("chosen.txt")
        let failure = FileOps.NoTrash(items: [try ChosenFile(item).snapshot])
        let files = environment.services.files
        var completions = 0
        await Deletion.confirm(.noTrash(failure), in: owner.window, files: files,
                               canAsk: { true }, present: windows.boundary.alert) { completions += 1 }.value
        let question = try #require(windows.alerts.first)
        try #require(question.window === owner.window && question.message.contains(item.lastPathComponent))
        if replaced {
            try FileManager.default.moveItem(at: item, to: tree.url("saved"))
            try Data("replacement".utf8).write(to: item)
        }
        question.answer(.alertFirstButtonReturn)
        let deadline = ContinuousClock.now + .seconds(10)
        while completions == 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(completions == 1)
        #expect(files.history.entries.isEmpty)
        if replaced {
            try #require(windows.alerts.count == 2)
            let report = try #require(windows.alerts.last)
            #expect(report.window === owner.window && report.message.contains(item.lastPathComponent))
            #expect(try Data(contentsOf: item) == Data("replacement".utf8))
            #expect(tree.snapshot() == ["chosen.txt", "chosen.txt.bak", "other/", "other/chosen.txt", "other/selected", "saved"])
        } else {
            #expect(windows.alerts.count == 1)
            #expect(tree.snapshot() == ["chosen.txt.bak", "other/", "other/chosen.txt", "other/selected"])
        }
    }

    @Test func aReadOnlyItemWithholdsTheWholeFallback() async throws {
        let tree = try TestTree("chosen", "chosen.txt", "protected")
        let environment = try IndependentEnvironment()
        let selected = [tree.url("chosen"), tree.url("protected")]
        let failure = FileOps.NoTrash(items: try selected.map { try ChosenFile($0).snapshot })
        let plan = await Deletion.plan(.noTrash(failure), copies: environment.services.copies,
                                       volume: { $0 == selected.last ? .readOnly : .writable })
        #expect(plan.candidates.isEmpty && plan.choices.isEmpty && plan.refused == selected)
        #expect(plan.readOnlyRefusal?.item == selected.last)
        #expect(tree.snapshot() == ["chosen", "chosen.txt", "protected"])
    }

    @Test func undoRechecksOwnershipAfterVolumePreflight() async throws {
        let tree = try TestTree("chosen", "spare", "chosen.txt")
        let environment = try IndependentEnvironment()
        let item = tree.url("chosen"), saved = tree.url("saved"), spare = tree.url("spare")
        let original = try #require(FileIdentity.read(item.path))
        let replacement = try #require(FileIdentity.read(spare.path))
        defer { TestTree.removeFromTrash(matching: [original, replacement]) }
        let result = await FileOps.trashForUndo([item], owns: { FileIdentity.read($0.path) == original },
                                                copies: environment.services.copies, volume: { url in
            do {
                try FileManager.default.moveItem(at: url, to: saved)
                try FileManager.default.moveItem(at: spare, to: url)
                return .writable
            } catch {
                Issue.record(error)
                return .readOnly
            }
        })
        #expect(result.moved.isEmpty && result.identities.isEmpty && result.failure == nil)
        #expect(FileIdentity.read(item.path) == replacement && FileIdentity.read(saved.path) == original)
        #expect(tree.snapshot() == ["chosen", "chosen.txt", "saved"])
    }

    @Test func aReplacedTargetCannotBeOfferedForPermanentDeletion() async throws {
        let environment = try IndependentEnvironment()
        let files = environment.services.files
        try await onDisk { volume in
            let chosen = volume.url("a"), sibling = volume.url("ab"), saved = volume.url("original")
            try Data("marker".utf8).write(to: volume.url(".Trashes"))
            try Data("a".utf8).write(to: chosen)
            try Data("b".utf8).write(to: sibling)
            let stopped = try await #require(throws: FileOps.NoTrash.self) {
                try await files.trash([chosen, sibling], undo: nil)
            }
            #expect(stopped.urls == [chosen, sibling])
            try FileManager.default.moveItem(at: chosen, to: saved)
            try Data("replacement".utf8).write(to: chosen)
            var notices = 0
            await Deletion.confirm(.noTrash(stopped), in: nil, files: files, canAsk: { true }, present: { alert, _, answer in
                #expect(alert.buttons.first?.hasDestructiveAction != true)
                notices += 1
                answer(.alertSecondButtonReturn)
            }) { Issue.record("The original selection is gone") }.value
            #expect(notices == 1)
            #expect(try Data(contentsOf: chosen) == Data("replacement".utf8))
            #expect(try Data(contentsOf: saved) == Data("a".utf8))
            #expect(try Data(contentsOf: sibling) == Data("b".utf8))
            #expect(files.history.entries.isEmpty)
        }
        withExtendedLifetime(environment) {}
    }

    @Test(arguments: [false, true])
    func aNewParentCannotBorrowTheOldParentsDecision(afterPlan: Bool) async throws {
        let tree = try TestTree("folder/a", "folder/ab", "other/a")
        let environment = try IndependentEnvironment()
        let item = tree.url("folder/a")
        let failure = FileOps.NoTrash(items: [try ChosenFile(item).snapshot])
        let source = Deletion.Source.noTrash(failure)
        let copies = environment.services.copies
        let first = await Deletion.plan(source, copies: copies)
        try #require(first.candidates == [item])
        try FileManager.default.moveItem(at: tree.url("folder"), to: tree.url("moved"))
        try tree.add(["folder/"])
        try FileManager.default.linkItem(at: tree.url("moved/a"), to: item)
        let plan = afterPlan ? first : await Deletion.plan(source, copies: copies)
        if afterPlan {
            let failures = await Deletion.deleteAll(plan.choices)
            #expect(failures.map(\.url) == [item])
        } else {
            #expect(plan.choices.isEmpty && plan.refused == [item])
        }
        #expect(tree.snapshot() == ["folder/", "folder/a", "moved/", "moved/a", "moved/ab", "other/", "other/a"])
    }

    @Test func theSidebarAsksItsOwnWindowOnlyAboutTheDrop() async throws {
        let tree = try TestTree("other/a")
        let windows = RecordingWindows()
        let environment = try IndependentEnvironment(windows: windows.boundary)
        let owner = try windows.open(tree.root, services: environment.services)
        defer { windows.detach() }
        await owner.browser.directoryReads.task?.value
        try await onDisk { volume in
            let file = volume.url("drop.txt"), sibling = volume.url("drop.txt.bak")
            try Data().write(to: volume.url(".Trashes"))
            try Data("a".utf8).write(to: file)
            try Data("b".utf8).write(to: sibling)
            let drop = try #require(owner.split.sidebar.moveToTrash([file]))
            await drop.value
            try #require(windows.alerts.count == 1)
            let alert = try #require(windows.alerts.first)
            #expect(alert.window === owner.window && alert.message.contains(file.lastPathComponent))
            #expect(!alert.message.contains(sibling.lastPathComponent))
            alert.answer(.alertSecondButtonReturn)
            #expect(try Data(contentsOf: file) == Data("a".utf8))
            #expect(try Data(contentsOf: sibling) == Data("b".utf8))
        }
        #expect(tree.snapshot() == ["other/", "other/a"])
    }

    @Test func cancellingTheOwnerDuringPlanningSuppressesTheQuestion() async throws {
        let tree = try TestTree("a", "ab", "other/a")
        let environment = try IndependentEnvironment()
        let failure = FileOps.NoTrash(items: [try ChosenFile(tree.url("a")).snapshot])
        var command: Task<Void, Never>?
        command = Task {
            let confirming = Deletion.confirm(.noTrash(failure), in: nil, files: environment.services.files, canAsk: {
                command?.cancel()
                return true
            }, present: { _, _, answer in
                Issue.record("A cancelled owner must not ask about permanent deletion")
                answer(.alertSecondButtonReturn)
            }) { Issue.record("Nothing was approved") }
            await Deletion.finishPlanning(confirming)
        }
        await command?.value
        #expect(command?.isCancelled == true)
        #expect(tree.snapshot() == ["a", "ab", "other/", "other/a"])
    }

    private final class Lifetime {}

    @Test(arguments: [false, true])
    func aDismissedConfirmationReleasesItsFilesAndIgnoresLateApproval(close: Bool) async throws {
        let tree = try TestTree("a", "ab", "a.txt", "other/a")
        let windows = RecordingWindows()
        let environment = try IndependentEnvironment(windows: windows.boundary)
        let owner = try windows.open(tree.root, services: environment.services)
        defer { windows.detach() }
        await owner.browser.directoryReads.task?.value
        let failure = FileOps.NoTrash(items: [try ChosenFile(tree.url("a")).snapshot])
        weak var held: Lifetime?
        do {
            let token = Lifetime()
            held = token
            await Deletion.confirm(.noTrash(failure), in: owner.window, files: environment.services.files,
                                   canAsk: { true }, present: windows.boundary.alert) {
                withExtendedLifetime(token) {}
                Issue.record("A stale approval deleted a file")
            }.value
        }
        let question = try #require(windows.alerts.first)
        try #require(held != nil)
        if close {
            owner.window?.close()
            try #require(owner.isClosed)
        } else {
            question.answer(.alertSecondButtonReturn)
            #expect(held == nil)
        }
        question.answer(.alertFirstButtonReturn)
        #expect(held == nil)
        #expect(tree.snapshot() == ["a", "a.txt", "ab", "other/", "other/a"])
    }
}
