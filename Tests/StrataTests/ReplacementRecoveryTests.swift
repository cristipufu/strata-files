import AppKit
import Testing
@testable import Strata
@testable import StrataFiles
@testable import StrataQueue
@testable import StrataModel

struct ReplacementRecoveryTests {
    private func withoutTrash() -> TransferEngine.Options {
        var options = TransferEngine.Options(verify: true, clone: false)
        options.moveToTrash = { _ in throw CocoaError(.fileWriteUnknown) }
        return options
    }

    private func replace(_ tree: TestTree, in env: IndependentEnvironment, mode: TransferMode = .copy,
                         undo: UndoManager? = nil) async -> TransferJob {
        let job = env.services.transfers.enqueue([tree.url("from/file")], to: tree.url("to"), mode: mode,
                                                  options: withoutTrash(), undo: undo, conflicts: .replace)
        await job.finished()
        return job
    }

    @Test(arguments: [TransferMode.copy, .move])
    func previousFileReturnsFromHistoryAfterRestart(_ mode: TransferMode) async throws {
        let tree = try TestTree("from/file", "to/file", "to/file2", "elsewhere/file")
        let env = try IndependentEnvironment()
        let job = await replace(tree, in: env, mode: mode)
        #expect(job.state == .finished && job.failures.isEmpty)
        #expect(tree.text("to/file") == "from/file")
        let history = OperationLog(storage: env.storage, copies: env.services.copies)
        let entry = try #require(history.entries.last)
        #expect(entry.recoveryDeadline != nil)
        let backup = try #require(entry.replacements.first?.to)
        #expect(try String(contentsOfFile: backup, encoding: .utf8) == "to/file")
        try await history.undo(entry, undoManager: nil)
        #expect(tree.text("to/file") == "to/file" && tree.text("from/file") == "from/file")
        #expect(tree.text("to/file2") == "to/file2" && tree.text("elsewhere/file") == "elsewhere/file")
        #expect(!FileManager.default.fileExists(atPath: backup))
    }

    @Test func nativeUndoAndRedoRestoreBothVersions() async throws {
        let tree = try TestTree("from/file", "to/file"), env = try IndependentEnvironment(), undo = UndoManager()
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        _ = await replace(tree, in: env, undo: undo)
        undo.endUndoGrouping()
        undo.undo()
        await FileOps.undoWork?.value
        #expect(tree.text("to/file") == "to/file")
        undo.redo()
        await FileOps.undoWork?.value
        #expect(tree.text("to/file") == "from/file")
        #expect(tree.text("from/file") == "from/file")
    }

    @Test func expiryOnlyRemovesOwnedBackupAndUndoCannotRemoveInstalledFile() async throws {
        let tree = try TestTree("from/file", "to/file", "to/other"), env = try IndependentEnvironment()
        _ = await replace(tree, in: env)
        let history = env.services.transfers.history
        let entry = try #require(history.entries.last)
        let backup = URL(fileURLWithPath: try #require(entry.replacements.first?.to))
        let deadline = try #require(entry.recoveryDeadline)
        let later = ReplacementRecovery(storage: env.storage, now: { deadline })
        let before = ReplacementRecovery(storage: env.storage, now: { deadline.addingTimeInterval(-1) })
        await before.expire()
        #expect(FileManager.default.fileExists(atPath: backup.path))
        await later.expire()
        #expect(!FileManager.default.fileExists(atPath: backup.deletingLastPathComponent().path))
        #expect(!(await history.canUndo(entry)))
        await #expect(throws: (any Error).self) { try await history.undo(entry, undoManager: nil) }
        #expect(tree.text("to/file") == "from/file" && tree.text("to/other") == "to/other")
    }

    @Test func changedOrRedirectedRecoveryIsNeverRemoved() async throws {
        let tree = try TestTree("from/file", "to/file", "other/previous"), env = try IndependentEnvironment()
        _ = await replace(tree, in: env)
        let entry = try #require(env.services.transfers.history.entries.last)
        let backup = URL(fileURLWithPath: try #require(entry.replacements.first?.to))
        let deadline = try #require(entry.recoveryDeadline)
        let later = ReplacementRecovery(storage: env.storage, now: { deadline })
        try Data("edited in place".utf8).write(to: backup)
        await later.expire()
        #expect(try String(contentsOf: backup, encoding: .utf8) == "edited in place")
        let directory = backup.deletingLastPathComponent()
        try FileManager.default.moveItem(at: directory, to: tree.url("original"))
        try FileManager.default.createSymbolicLink(at: directory, withDestinationURL: tree.url("other"))
        await later.expire()
        #expect(tree.text("other/previous") == "other/previous")
        #expect(!(await env.services.transfers.history.canUndo(entry)))
    }

    @Test func replaceAllNeverAuthorizesAPermanentOverwrite() async throws {
        let tree = try TestTree("from/file", "from/second", "to/file", "to/second")
        let env = try IndependentEnvironment()
        let storage = SecureStorage.Context(directory: tree.url("locked"), caches: tree.url("cache"), key: nil)
        let history = OperationLog(storage: storage, copies: env.services.copies)
        let queue = TransferQueue(preferences: env.preferences, history: history, copies: env.services.copies)
        var permanent: [String] = []
        let resolver = ConflictResolver { conflict in
            guard conflict.requiresFallbackDecision else { return .init(decision: .replace, applyToAll: true) }
            permanent.append(conflict.existing.lastPathComponent)
            return .init(decision: conflict.existing.lastPathComponent == "file" ? .replaceWithoutUndo : .skip, applyToAll: true)
        }
        let job = queue.enqueue([tree.url("from/file"), tree.url("from/second")], to: tree.url("to"),
                                mode: .copy, options: withoutTrash(), undo: nil, conflicts: resolver)
        await job.finished()
        #expect(permanent == ["file", "second"])
        #expect(job.failures.isEmpty && tree.text("to/file") == "from/file" && tree.text("to/second") == "to/second")
        #expect(history.entries.isEmpty)
    }
}

extension ReplacementRecoveryTests {
    @Test func aWritableMountedVolumeWithoutTrashSupportsCopyMoveAndUndo() async throws {
        let volume = try await ScratchVolume.make()
        let files = FileManager.default
        // This is the exclusively leased test image. Preserve its Trash exactly as found for the next lease.
        let trash = volume.root.appending(path: ".Trashes")
        let parked = volume.root.appending(path: UUID().uuidString)
        let hadTrash = TransferEngine.exists(trash)
        if hadTrash { try files.moveItem(at: trash, to: parked) }
        defer { if hadTrash { try? files.moveItem(at: parked, to: trash) } }
        try Data().write(to: trash, options: .withoutOverwriting)
        defer { try? files.removeItem(at: trash) }
        let folder = volume.root.appending(path: UUID().uuidString)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: folder) }
        for mode in [TransferMode.copy, .move] {
            let tree = try TestTree("source/report"), env = try IndependentEnvironment()
            let destination = folder.appending(path: "report")
            try Data("old".utf8).write(to: destination)
            let control = folder.appending(path: UUID().uuidString)
            try Data().write(to: control)
            #expect(throws: (any Error).self) { try TransferEngine.trash(control) }
            let job = env.services.transfers.enqueue([tree.url("source/report")], to: folder, mode: mode,
                                                       verify: true, undo: nil, conflicts: .replace)
            await job.finished()
            #expect(job.state == .finished && job.failures.isEmpty)
            #expect(try String(contentsOf: destination, encoding: .utf8) == "source/report")
            let history = OperationLog(storage: env.storage, copies: env.services.copies)
            let entry = try #require(history.entries.last)
            #expect(entry.recoveryDeadline != nil)
            try await history.undo(entry, undoManager: nil)
            #expect(try String(contentsOf: destination, encoding: .utf8) == "old")
            #expect(tree.text("source/report") == "source/report")
        }
    }

    @Test(arguments: [false, true])
    func restartRestoresAnInterruptedPublicationOnlyWhenTheNameIsFree(_ occupied: Bool) async throws {
        let tree = try TestTree("from/file", "to/file", "unrelated"), env = try IndependentEnvironment()
        _ = await replace(tree, in: env)
        let pair = try #require(env.services.transfers.history.entries.last?.replacements.first)
        let backup = URL(fileURLWithPath: pair.to)
        let id = try #require(ReplacementRecovery.id(for: backup))
        let ticket = env.storage.url("Replacements/" + id.uuidString)
        let bytes = try #require(env.storage.read(ticket))
        var receipt = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        receipt["committed"] = false
        try env.storage.write(JSONSerialization.data(withJSONObject: receipt), to: ticket)
        try FileManager.default.moveItem(at: tree.url("to/file"), to: tree.url("staged"))
        if occupied { try Data("someone else's file".utf8).write(to: tree.url("to/file")) }
        let reopened = ReplacementRecovery(storage: env.storage)
        let attention = await reopened.expire()
        if occupied {
            #expect(attention.map(\.path) == [backup.path])
            #expect(tree.text("to/file") == "someone else's file")
            #expect(try String(contentsOf: backup, encoding: .utf8) == "to/file")
        } else {
            #expect(attention.isEmpty && tree.text("to/file") == "to/file")
            #expect(!TransferEngine.exists(backup) && !TransferEngine.exists(ticket))
        }
        #expect(tree.text("unrelated") == "unrelated")
    }
}

extension ReplacementRecoveryTests {
    @Test func expirationWaitsForAnUndoInProgress() async throws {
        let tree = try TestTree("from/file", "to/file"), env = try IndependentEnvironment()
        _ = await replace(tree, in: env)
        let history = env.services.transfers.history
        let entry = try #require(history.entries.last)
        let backup = URL(fileURLWithPath: try #require(entry.replacements.first?.to))
        let deadline = try #require(entry.recoveryDeadline)
        let later = ReplacementRecovery(storage: env.storage, now: { deadline })
        do {
            let access = try await history.recovery.access(for: entry.replacements)
            defer { withExtendedLifetime(access) {} }
            await later.expire()
            #expect(try String(contentsOf: backup, encoding: .utf8) == "to/file")
        }
        await later.expire()
        #expect(!TransferEngine.exists(backup))
        #expect(tree.text("to/file") == "from/file")
    }

    @Test(arguments: [false, true])
    func restartFinishesOnlyAnOwnedDisposal(_ substituted: Bool) async throws {
        let tree = try TestTree("from/file", "to/file"), env = try IndependentEnvironment()
        _ = await replace(tree, in: env)
        let entry = try #require(env.services.transfers.history.entries.last)
        let backup = URL(fileURLWithPath: try #require(entry.replacements.first?.to))
        let directory = backup.deletingLastPathComponent()
        let parked = directory.appending(path: "discard-previous")
        try FileManager.default.moveItem(at: backup, to: parked)
        if substituted { try Data("someone else's file".utf8).write(to: parked) }
        let deadline = try #require(entry.recoveryDeadline)
        let later = ReplacementRecovery(storage: env.storage, now: { deadline })
        let attention = await later.expire()
        if substituted {
            #expect(attention.map(\.path) == [directory.path])
            #expect(try String(contentsOf: parked, encoding: .utf8) == "someone else's file")
        } else {
            #expect(attention.isEmpty && !TransferEngine.exists(directory))
        }
        #expect(tree.text("to/file") == "from/file")
    }

    @Test(arguments: [TransferMode.copy, .move])
    func failedTrashRollbackReportsItsLocationAndPreservesConcurrentFiles(_ mode: TransferMode) async throws {
        let tree = try TestTree("from/file", "to/file", "to/file2"), env = try IndependentEnvironment()
        let backup = tree.url("parked")
        var options = withoutTrash()
        options.moveToTrash = { destination in
            try FileManager.default.moveItem(at: destination, to: backup)
            try Data("concurrent file".utf8).write(to: destination, options: .withoutOverwriting)
            return backup
        }
        let job = env.services.transfers.enqueue([tree.url("from/file")], to: tree.url("to"), mode: mode,
                                                  options: options, undo: nil, conflicts: .replace)
        await job.finished()
        #expect(job.failures.contains { $0.message.contains(backup.path) })
        #expect(tree.text("parked") == "to/file" && tree.text("to/file") == "concurrent file")
        #expect(tree.text("from/file") == "from/file" && tree.text("to/file2") == "to/file2")
    }

    @Test(arguments: [TransferItem.Operation.copy, .rename, .copyThenDelete])
    func stopWhileTrashSucceedsRestoresTheOriginal(_ operation: TransferItem.Operation) throws {
        let tree = try TestTree("from/file", "to/file", "to/file2")
        let before = tree.snapshot(), control = TransferControl(), backup = tree.url("parked")
        let item = TransferItem(source: tree.url("from/file"), destination: tree.url("to/file"), operation: operation, decision: .replace)
        let original = try #require(FileIdentity.read(item.destination.path))
        var options = TransferEngine.Options(verify: true, clone: false)
        options.moveToTrash = { destination in
            try FileManager.default.moveItem(at: destination, to: backup)
            control.cancel()
            return backup
        }
        let result = TransferEngine.perform(0, item, options: options, control: control, progress: TransferProgress())
        #expect(result.outcome == .cancelled && result.failures.isEmpty && result.replaced == nil && !result.sourceRemoved)
        #expect(FileIdentity.read(item.destination.path) == original)
        #expect(tree.text("from/file") == "from/file" && tree.text("to/file") == "to/file" && tree.text("to/file2") == "to/file2")
        #expect(tree.snapshot() == before)
    }

    @Test(arguments: [false, true])
    func replaceOnlyAppliesToTheFolderOrLinkShownInTheConflict(_ link: Bool) async throws {
        let destination = link ? "to/folder -> sibling" : "to/folder/original"
        let tree = try TestTree("from/folder/incoming", destination, "sibling/keep", "to/folder2/keep")
        let env = try IndependentEnvironment(), transfers = env.services.transfers
        let backup = tree.url("parked"), saved = tree.url("saved"), current = tree.url("to/folder")
        var options = TransferEngine.Options()
        options.moveToTrash = { destination in
            try FileManager.default.moveItem(at: destination, to: backup)
            return backup
        }
        let resolver = ConflictResolver { _ in
            do {
                try FileManager.default.moveItem(at: current, to: saved)
                try tree.add(["to/folder/other"])
            } catch { Issue.record(error) }
            return .init(decision: .replace)
        }
        let job = transfers.enqueue([tree.url("from/folder")], to: tree.url("to"), mode: .move,
                                    options: options, undo: nil, conflicts: resolver)
        await job.finished()
        #expect(job.state == .failed && !job.failures.isEmpty && transfers.history.entries.isEmpty)
        #expect(!TransferEngine.exists(backup) && tree.text("from/folder/incoming") == "from/folder/incoming")
        #expect(tree.text("to/folder/other") == "to/folder/other" && tree.text("to/folder2/keep") == "to/folder2/keep")
        #expect(tree.text("sibling/keep") == "sibling/keep")
        if link { #expect(tree.snapshot().contains("saved -> sibling")) }
        else { #expect(tree.text("saved/original") == "to/folder/original") }
    }

    @Test(arguments: [ConflictDecision.replace, .keepBoth])
    func aVacantNameCannotRedirectTheTransferToADifferentParent(_ decision: ConflictDecision) async throws {
        let tree = try TestTree("from/file", "to/file", "to/file2")
        let env = try IndependentEnvironment(), transfers = env.services.transfers
        let resolver = ConflictResolver { _ in
            do {
                try FileManager.default.moveItem(at: tree.url("to"), to: tree.url("saved"))
                try tree.add(["to/new"])
            } catch { Issue.record(error) }
            return .init(decision: decision)
        }
        let job = transfers.enqueue([tree.url("from/file")], to: tree.url("to"), mode: .move,
                                    options: .init(), undo: nil, conflicts: resolver)
        await job.finished()
        #expect(job.state == .failed && !job.failures.isEmpty && transfers.history.entries.isEmpty)
        #expect(tree.text("from/file") == "from/file" && tree.text("saved/file") == "to/file")
        #expect(tree.text("saved/file2") == "to/file2" && tree.text("to/new") == "to/new")
        #expect(tree.snapshot() == ["from/", "from/file", "saved/", "saved/file", "saved/file2", "to/", "to/new"])
    }

    @Test func movingAFolderCannotTakeASubstituteAfterTrash() async throws {
        let tree = try TestTree("from/folder/incoming", "to/folder/original", "sibling/keep")
        let env = try IndependentEnvironment(), transfers = env.services.transfers
        let source = tree.url("from/folder"), parked = tree.url("parked"), saved = tree.url("saved"), sibling = tree.url("sibling")
        var options = TransferEngine.Options()
        options.moveToTrash = { destination in
            let files = FileManager.default
            try files.moveItem(at: destination, to: parked)
            try files.moveItem(at: source, to: saved)
            try files.createSymbolicLink(at: source, withDestinationURL: sibling)
            return parked
        }
        let job = transfers.enqueue([source], to: tree.url("to"), mode: .move, options: options, undo: nil, conflicts: .replace)
        await job.finished()
        #expect(job.state == .failed && !job.failures.isEmpty && transfers.history.entries.isEmpty)
        #expect(tree.text("sibling/keep") == "sibling/keep" && tree.text("saved/incoming") == "from/folder/incoming")
        #expect(tree.text("to/folder/original") == "to/folder/original")
        #expect(tree.snapshot() == ["from/", "from/folder -> sibling", "saved/", "saved/incoming", "sibling/", "sibling/keep",
                                    "to/", "to/folder/", "to/folder/original"])
    }

    nonisolated enum TrashChange: CaseIterable, Sendable { case parent, backup, backupContents }

    @Test(arguments: TrashChange.allCases)
    func trashCannotAuthorizeAChangedParentOrBackup(_ change: TrashChange) async throws {
        let tree = try TestTree("from/file", "to/file", "to/file2"), env = try IndependentEnvironment()
        let backup = tree.url("parked"), saved = tree.url("saved")
        var options = TransferEngine.Options()
        options.moveToTrash = { destination in
            let files = FileManager.default
            try files.moveItem(at: destination, to: backup)
            switch change {
            case .parent:
                let parent = destination.deletingLastPathComponent()
                try files.moveItem(at: parent, to: saved)
                try files.createDirectory(at: parent, withIntermediateDirectories: false)
            case .backup:
                try files.moveItem(at: backup, to: saved)
                try Data("other".utf8).write(to: backup, options: .withoutOverwriting)
            case .backupContents:
                try Data("edited version".utf8).write(to: backup)
            }
            return backup
        }
        let transfers = env.services.transfers
        let job = transfers.enqueue([tree.url("from/file")], to: tree.url("to"), mode: .move,
                                    options: options, undo: nil, conflicts: .replace)
        await job.finished()
        #expect(job.state == .failed && job.failures.contains { $0.message.contains(backup.path) })
        #expect(transfers.history.entries.isEmpty && tree.text("from/file") == "from/file")
        #expect(!TransferEngine.exists(tree.url("to/file")))
        #expect(tree.text(change == .parent ? "saved/file2" : "to/file2") == "to/file2")
        switch change {
        case .parent: #expect(tree.text("parked") == "to/file")
        case .backup: #expect(tree.text("parked") == "other" && tree.text("saved") == "to/file")
        case .backupContents: #expect(tree.text("parked") == "edited version")
        }
    }

    @Test(arguments: [ConflictDecision.keepBoth, .stop, .replaceWithoutUndo])
    func permanentPromptHonorsCancellationKeepBothAndInterveningEdits(_ choice: ConflictDecision) async throws {
        let tree = try TestTree("from/file", "to/file"), env = try IndependentEnvironment()
        let storage = SecureStorage.Context(directory: tree.url("locked"), caches: tree.url("cache"), key: nil)
        let history = OperationLog(storage: storage, copies: env.services.copies)
        let queue = TransferQueue(preferences: env.preferences, history: history, copies: env.services.copies)
        let resolver = ConflictResolver { conflict in
            guard conflict.requiresFallbackDecision else { return .init(decision: .replace) }
            if choice == .replaceWithoutUndo {
                do { try Data("a newer version".utf8).write(to: conflict.existing) }
                catch { Issue.record(error) }
            }
            return .init(decision: choice)
        }
        let job = queue.enqueue([tree.url("from/file")], to: tree.url("to"), mode: .copy,
                                options: withoutTrash(), undo: nil, conflicts: resolver)
        await job.finished()
        if choice == .replaceWithoutUndo {
            #expect(!job.failures.isEmpty && tree.text("to/file") == "a newer version")
        } else {
            #expect(tree.text("to/file") == "to/file")
        }
        if choice == .keepBoth {
            let created = try #require(history.entries.last?.created.first)
            #expect(created != tree.url("to/file").path)
            #expect(try String(contentsOfFile: created, encoding: .utf8) == "from/file")
        } else {
            #expect(history.entries.isEmpty)
        }
        #expect(tree.text("from/file") == "from/file")
    }
}

extension ReplacementRecoveryTests {
    @Test func undoNeverTakesAnOccupiedRecoverySlot() async throws {
        let tree = try TestTree("from/file", "to/file"), env = try IndependentEnvironment()
        _ = await replace(tree, in: env)
        let history = env.services.transfers.history
        let entry = try #require(history.entries.last)
        let backup = URL(fileURLWithPath: try #require(entry.replacements.first?.to))
        let occupied = backup.deletingLastPathComponent().appending(path: "incoming")
        try Data("unrelated".utf8).write(to: occupied, options: .withoutOverwriting)
        await #expect(throws: (any Error).self) { try await history.undo(entry, undoManager: nil) }
        #expect(try String(contentsOf: occupied, encoding: .utf8) == "unrelated")
        #expect(try String(contentsOf: backup, encoding: .utf8) == "to/file")
        #expect(tree.text("to/file") == "from/file")
    }
}

extension ReplacementRecoveryTests {
    @Test(arguments: [false, true])
    func restartDuringUndoKeepsBothVersions(_ occupied: Bool) async throws {
        let tree = try TestTree("from/file", "to/file"), env = try IndependentEnvironment()
        _ = await replace(tree, in: env)
        let history = env.services.transfers.history
        let pair = try #require(history.entries.last?.replacements.first)
        let backup = URL(fileURLWithPath: pair.to)
        let installed = try history.recovery.parkForUndo(tree.url("to/file"), backup: backup)
        if occupied { try Data("someone else's file".utf8).write(to: tree.url("to/file"), options: .withoutOverwriting) }
        let reopened = ReplacementRecovery(storage: env.storage)
        let attention = await reopened.expire()
        if occupied {
            #expect(attention.map(\.path) == [backup.deletingLastPathComponent().path])
            #expect(tree.text("to/file") == "someone else's file")
            #expect(try String(contentsOf: backup, encoding: .utf8) == "to/file")
        } else {
            #expect(attention.isEmpty && tree.text("to/file") == "to/file")
        }
        #expect(try String(contentsOf: installed, encoding: .utf8) == "from/file")
    }
}

extension ReplacementRecoveryTests {
    @Test func aVolumeWithoutAtomicExchangeOffersOnlyChoicesItCanHonor() async throws {
        let volume = try await ScratchVolume.make(fileSystem: "ExFAT")
        let folder = volume.root.appending(path: UUID().uuidString)
        let files = FileManager.default
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: folder) }
        let capabilities = try folder.resourceValues(forKeys: [.volumeSupportsSwapRenamingKey])
        try #require(capabilities.volumeSupportsSwapRenaming != true)
        let tree = try TestTree("from/report"), env = try IndependentEnvironment()
        let storage = SecureStorage.Context(directory: tree.url("locked"), caches: tree.url("cache"), key: nil)
        let history = OperationLog(storage: storage, copies: env.services.copies)
        let queue = TransferQueue(preferences: env.preferences, history: history, copies: env.services.copies)
        // Also exercise a healthy receipt store when the actual filesystem rejects exclusive rename.
        let probe = folder.appending(path: "probe")
        try Data().write(to: probe, options: .withoutOverwriting)
        var queues = [queue]
        if renamex_np(probe.path, folder.appending(path: "moved-probe").path, UInt32(RENAME_EXCL)) != 0 {
            try #require(errno == ENOTSUP || errno == EINVAL)
            queues.append(env.services.transfers)
        }
        let original = folder.appending(path: "report")
        try Data("previous".utf8).write(to: original)
        for queue in queues {
            for choice in [ConflictDecision.replaceWithoutUndo, .keepBoth] {
                var fallbacks: [ReplacementChoices] = []
                let resolver = ConflictResolver { conflict in
                    guard conflict.requiresFallbackDecision else { return .init(decision: .replace) }
                    fallbacks.append(conflict.replacementChoices)
                    return .init(decision: choice)
                }
                let job = queue.enqueue([tree.url("from/report")], to: folder, mode: .copy,
                                        options: withoutTrash(), undo: nil, conflicts: resolver)
                await job.finished()
                #expect(fallbacks == [.keepBothOrSkip] && job.failures.isEmpty)
                #expect(!TestTree.listing(of: folder).contains { $0.hasPrefix(".strata-recovery-") })
                #expect(try String(contentsOf: original, encoding: .utf8) == "previous")
                #expect(tree.text("from/report") == "from/report")
                if choice == .keepBoth {
                    let other = try #require(job.createdItems.first)
                    #expect(other.path != original.path)
                    #expect(try String(contentsOf: other, encoding: .utf8) == "from/report")
                } else {
                    #expect(job.createdItems.isEmpty)
                }
            }
        }
    }
}
