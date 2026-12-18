import AppKit
import Testing
@testable import Strata
@testable import StrataFiles
@testable import StrataQueue
@testable import StrataModel
@testable import StrataSupport

/// A mounted volume without swap, a refused Trash, and a driver without exclusive rename.
/// Everything else, including reservations, copies, verification and the recovery ledger, is real.
struct SharedVolumeReplacementTests {
    private nonisolated static func unsupported(_: Int32, _: String, _: Int32, _: String) throws {
        throw POSIXError(.ENOTSUP)
    }

    private func queue(_ env: IndependentEnvironment, rename: @escaping ExclusiveRename.Attempt = unsupported) -> TransferQueue {
        let recovery = ReplacementRecovery(storage: env.storage, rename: rename)
        let history = OperationLog(recovery: recovery, copies: env.services.copies)
        return TransferQueue(preferences: env.preferences, history: history, copies: env.services.copies)
    }

    private var options: TransferEngine.Options {
        var options = TransferEngine.Options(verify: true, clone: false)
        options.moveToTrash = { _ in throw CocoaError(.featureUnsupported) }
        return options
    }

    @Test(arguments: [TransferMode.copy, .move])
    func oneReplaceKeepsTheOriginalForReopenedHistory(_ mode: TransferMode) async throws {
        let volume = try await ScratchVolume.make(fileSystem: "HFS+")
        let folder = volume.root.appending(path: UUID().uuidString)
        let files = FileManager.default
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: folder) }
        let target = folder.appending(path: "report"), sibling = folder.appending(path: "report2")
        try Data("previous".utf8).write(to: target)
        try Data("other".utf8).write(to: sibling)
        try #require(target.resourceValues(forKeys: [.volumeSupportsSwapRenamingKey]).volumeSupportsSwapRenaming != true)
        let before = TestTree.listing(of: folder)
        let tree = try TestTree("from/report", "elsewhere/report"), env = try IndependentEnvironment()
        let transfers = queue(env)
        var prompts: [ReplacementChoices] = []
        let resolver = ConflictResolver { conflict in
            prompts.append(conflict.replacementChoices)
            return .init(decision: conflict.requiresFallbackDecision ? .skip : .replace)
        }
        let job = transfers.enqueue([tree.url("from/report")], to: folder, mode: mode,
                                    options: options, undo: nil, conflicts: resolver)
        await job.finished()
        #expect(prompts == [.standard])
        #expect(job.state == .finished && job.failures.isEmpty && job.skippedCount == 0)
        #expect(try String(contentsOf: target, encoding: .utf8) == "from/report")
        #expect(TransferEngine.exists(tree.url("from/report")) == (mode == .copy))
        let history = queue(env).history
        let entry = try #require(history.entries.last)
        let backup = try #require(entry.replacements.first?.to)
        #expect(entry.recoveryDeadline != nil)
        #expect(try String(contentsOfFile: backup, encoding: .utf8) == "previous")
        try await history.undo(entry, undoManager: nil)
        #expect(try String(contentsOf: target, encoding: .utf8) == "previous")
        #expect(try String(contentsOf: sibling, encoding: .utf8) == "other")
        #expect(tree.text("from/report") == "from/report" && tree.text("elsewhere/report") == "elsewhere/report")
        #expect(TestTree.listing(of: folder).filter { !$0.hasPrefix(".strata-recovery-") } == before)
    }
}

extension SharedVolumeReplacementTests {
    @Test(arguments: [POSIXErrorCode.ENOTSUP, .EOPNOTSUPP, .ENOSYS, .EINVAL])
    func reservationSupportsNativeUndoRedoAndExpiry(_ code: POSIXErrorCode) async throws {
        let tree = try TestTree("from/file", "to/file", "to/file2", "other/file")
        let before = tree.snapshot(), env = try IndependentEnvironment(), undo = UndoManager()
        let transfers = queue(env) { _, _, _, _ in throw POSIXError(code) }
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        let job = transfers.enqueue([tree.url("from/file")], to: tree.url("to"), mode: .copy,
                                    options: options, undo: undo, conflicts: .replace)
        await job.finished()
        undo.endUndoGrouping()
        try #require(job.state == .finished && job.failures.isEmpty && undo.canUndo)
        let entry = try #require(transfers.history.entries.last)
        let deadline = try #require(entry.recoveryDeadline)
        let previous = URL(fileURLWithPath: try #require(entry.replacements.first?.to))
        let recovery = previous.deletingLastPathComponent()
        #expect(TestTree.listing(of: recovery) == ["previous"])
        #expect(tree.text("to/file") == "from/file")
        undo.undo()
        await FileOps.undoWork?.value
        #expect(tree.text("to/file") == "to/file")
        #expect(TestTree.listing(of: recovery) == ["incoming"])
        undo.redo()
        await FileOps.undoWork?.value
        #expect(tree.text("to/file") == "from/file")
        #expect(TestTree.listing(of: recovery) == ["previous"])
        let later = ReplacementRecovery(storage: env.storage, now: { deadline }, rename: Self.unsupported)
        #expect(await later.expire().isEmpty)
        #expect(tree.snapshot() == before)
        #expect(tree.text("to/file") == "from/file" && tree.text("from/file") == "from/file")
        #expect(tree.text("to/file2") == "to/file2" && tree.text("other/file") == "other/file")
    }

    @Test(arguments: ["previous", "file"])
    func failureToParkOrPublishKeepsBothFiles(_ failingTarget: String) async throws {
        let tree = try TestTree("from/file", "to/file", "to/file2"), env = try IndependentEnvironment()
        let before = tree.snapshot(), old = FileIdentity.read(tree.url("to/file").path)
        let transfers = queue(env) { _, source, _, target in
            if target == failingTarget && source != "previous" { throw POSIXError(.EACCES) }
            throw POSIXError(.ENOTSUP)
        }
        let job = transfers.enqueue([tree.url("from/file")], to: tree.url("to"), mode: .copy,
                                    options: options, undo: nil, conflicts: .replace)
        await job.finished()
        #expect(job.state == .failed && !job.failures.isEmpty)
        #expect(transfers.history.entries.isEmpty)
        #expect(FileIdentity.read(tree.url("to/file").path) == old)
        #expect(tree.text("from/file") == "from/file" && tree.text("to/file") == "to/file")
        #expect(tree.snapshot() == before)
    }

    nonisolated enum Arrival: CaseIterable, Sendable { case file, empty, link }

    @Test(arguments: Arrival.allCases)
    func anotherWriterTakesTheNameWhileTheOriginalIsParked(_ arrival: Arrival) async throws {
        let tree = try TestTree("from/file", "to/file", "to/file2", "other/file"), env = try IndependentEnvironment()
        let target = tree.url("to/file"), unrelated = tree.url("other/file")
        let contents = arrival == .empty ? "" : "new arrival"
        let transfers = queue(env) { _, source, _, name in
            if name == "file", source != "previous" {
                if arrival == .link {
                    try FileManager.default.createSymbolicLink(at: target, withDestinationURL: unrelated)
                } else {
                    try Data(contents.utf8).write(to: target, options: .withoutOverwriting)
                }
            }
            throw POSIXError(.ENOTSUP)
        }
        let job = transfers.enqueue([tree.url("from/file")], to: tree.url("to"), mode: .copy,
                                    options: options, undo: nil, conflicts: .replace)
        await job.finished()
        let name = try #require(tree.snapshot().first { $0.hasSuffix("/previous") })
        let parked = tree.url(name).lexicallyStandardized
        #expect(job.state == .failed && job.failures.contains { $0.message.contains(parked.path) })
        #expect(transfers.history.entries.isEmpty)
        let recovered = queue(env).history.recovery
        #expect(await recovered.expire().map(\.path) == [parked.path])
        #expect(tree.text(name) == "to/file" && tree.text("to/file2") == "to/file2")
        #expect(tree.text("from/file") == "from/file" && tree.text("other/file") == "other/file")
        if arrival == .link {
            #expect(tree.snapshot().contains("to/file -> other/file"))
        } else {
            #expect(tree.text("to/file") == contents)
        }
        try FileManager.default.removeItem(at: target)
        #expect(await recovered.expire().isEmpty)
        #expect(tree.text("to/file") == "to/file")
        #expect(tree.snapshot() == ["from/", "from/file", "other/", "other/file", "to/", "to/file", "to/file2"])
    }

    @Test(arguments: ["previous", "file"])
    func cancellationDuringReservationRestoresTheOriginal(_ stopAt: String) throws {
        let tree = try TestTree("from/file", "to/file", "to/file2"), env = try IndependentEnvironment()
        let before = tree.snapshot(), control = TransferControl()
        var settings = options
        settings.recovery = ReplacementRecovery(storage: env.storage, rename: { _, source, _, target in
            if target == stopAt && source != "previous" { control.cancel() }
            throw POSIXError(.ENOTSUP)
        })
        let item = TransferItem(source: tree.url("from/file"), destination: tree.url("to/file"), operation: .copy, decision: .replace)
        let result = TransferEngine.perform(0, item, options: settings, control: control, progress: TransferProgress())
        #expect(result.outcome == .cancelled && result.failures.isEmpty && result.replaced == nil)
        #expect(tree.text("from/file") == "from/file" && tree.text("to/file") == "to/file")
        #expect(tree.snapshot() == before)
    }
}

extension SharedVolumeReplacementTests {
    @Test(arguments: [false, true])
    func reservationNeverAuthorizesALaterEditOrReplacement(_ substitute: Bool) async throws {
        let tree = try TestTree("from/file", "to/file", "to/file2"), env = try IndependentEnvironment()
        let current = tree.url("to/file"), saved = tree.url("saved")
        let transfers = queue(env) { _, _, _, name in
            if name == "previous" {
                if substitute { try FileManager.default.moveItem(at: current, to: saved) }
                try Data("a newer version".utf8).write(to: current)
            }
            throw POSIXError(.ENOTSUP)
        }
        let job = transfers.enqueue([tree.url("from/file")], to: tree.url("to"), mode: .copy,
                                    options: options, undo: nil, conflicts: .replace)
        await job.finished()
        #expect(job.state == .failed && !job.failures.isEmpty && transfers.history.entries.isEmpty)
        #expect(job.failures.allSatisfy { !$0.message.contains(".strata-recovery-") })
        #expect(tree.text("to/file") == "a newer version" && tree.text("from/file") == "from/file")
        #expect(tree.text("to/file2") == "to/file2")
        if substitute { #expect(tree.text("saved") == "to/file") }
        let expected = ["from/", "from/file", "to/", "to/file", "to/file2"] + (substitute ? ["saved"] : [])
        #expect(tree.snapshot() == expected.sorted())
    }

    @Test func aReplacedParentCannotAuthorizeEvenTheSameFile() async throws {
        let tree = try TestTree("from/file", "to/file", "to/file2"), env = try IndependentEnvironment()
        let original = tree.url("original"), previous = original.appending(path: "file")
        var settings = options
        settings.moveToTrash = { destination in
            let parent = destination.deletingLastPathComponent()
            try FileManager.default.moveItem(at: parent, to: original)
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
            try FileManager.default.linkItem(at: previous, to: destination)
            throw CocoaError(.featureUnsupported)
        }
        let transfers = queue(env)
        let job = transfers.enqueue([tree.url("from/file")], to: tree.url("to"), mode: .move,
                                    options: settings, undo: nil, conflicts: .replace)
        await job.finished()
        #expect(job.state == .failed && transfers.history.entries.isEmpty)
        #expect(tree.text("from/file") == "from/file" && tree.text("to/file") == "to/file")
        #expect(tree.text("original/file") == "to/file" && tree.text("original/file2") == "to/file2")
        #expect(tree.snapshot() == ["from/", "from/file", "original/", "original/file", "original/file2", "to/", "to/file"])
    }

    @Test(arguments: [false, true])
    func occupiedUndoSlotIsNeverReused(_ link: Bool) async throws {
        let tree = try TestTree("from/file", "to/file", "to/file2", "other/file")
        let env = try IndependentEnvironment(), transfers = queue(env)
        let job = transfers.enqueue([tree.url("from/file")], to: tree.url("to"), mode: .copy,
                                    options: options, undo: nil, conflicts: .replace)
        await job.finished()
        let history = transfers.history
        let entry = try #require(history.entries.last)
        let backup = URL(fileURLWithPath: try #require(entry.replacements.first?.to))
        let occupied = backup.deletingLastPathComponent().appending(path: "incoming")
        if link {
            try FileManager.default.createSymbolicLink(at: occupied, withDestinationURL: tree.url("other/file"))
        } else {
            try Data().write(to: occupied, options: .withoutOverwriting)
        }
        let owner = try #require(FileIdentity.read(occupied.path))
        let before = tree.snapshot()
        await #expect(throws: (any Error).self) { try await history.undo(entry, undoManager: nil) }
        #expect(try String(contentsOf: backup, encoding: .utf8) == "to/file")
        #expect(tree.text("to/file") == "from/file" && tree.text("other/file") == "other/file")
        #expect(FileIdentity.read(occupied.path) == owner && tree.snapshot() == before)
    }
}

extension SharedVolumeReplacementTests {
    /// The server may apply a rename before the client loses the reply.
    @Test(arguments: ["previous", "file"])
    func lostReplyNeverCausesAnotherReplacement(_ lostAt: String) async throws {
        let tree = try TestTree("from/file", "to/file", "to/file2"), env = try IndependentEnvironment()
        let before = tree.snapshot()
        let transfers = queue(env) { from, source, to, target in
            if target == lostAt && source != "previous" {
                try ExclusiveRename.native(from, source, to, target)
                throw POSIXError(.EIO)
            }
            throw POSIXError(.ENOTSUP)
        }
        var prompts: [ReplacementChoices] = []
        let resolver = ConflictResolver { conflict in
            prompts.append(conflict.replacementChoices)
            return .init(decision: .replace)
        }
        let job = transfers.enqueue([tree.url("from/file")], to: tree.url("to"), mode: .copy,
                                    options: options, undo: nil, conflicts: resolver)
        await job.finished()
        #expect(prompts == [.standard] && job.state == .failed && transfers.history.entries.isEmpty)
        #expect(tree.text("from/file") == "from/file" && tree.text("to/file2") == "to/file2")
        if lostAt == "previous" {
            #expect(tree.snapshot() == before && tree.text("to/file") == "to/file")
        } else {
            let name = try #require(tree.snapshot().first { $0.hasSuffix("/previous") })
            let backup = tree.url(name).lexicallyStandardized.path
            #expect(job.failures.contains { $0.message.contains(backup) })
            #expect(await transfers.history.recovery.expire().map(\.path) == [backup])
            #expect(tree.text("to/file") == "from/file" && tree.text(name) == "to/file")
        }
    }
}

extension SharedVolumeReplacementTests {
    @Test(arguments: [TransferMode.copy, .move], [false, true])
    func incomingEditsDuringTrashPreventReplacement(_ mode: TransferMode, trashSucceeds: Bool) async throws {
        let tree = try TestTree("from/file", "to/file", "to/file2"), env = try IndependentEnvironment()
        let before = tree.snapshot(), transfers = queue(env)
        let source = tree.url("from/file"), backup = tree.url("parked")
        var settings = options
        settings.moveToTrash = { destination in
            let files = FileManager.default
            let incoming: URL
            if mode == .move { incoming = source }
            else {
                let folder = destination.deletingLastPathComponent()
                let siblings = try files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                incoming = try #require(siblings.first { $0.lastPathComponent.hasPrefix(".file.strata-") })
            }
            try Data("changed while waiting".utf8).write(to: incoming)
            guard trashSucceeds else { throw CocoaError(.featureUnsupported) }
            try files.moveItem(at: destination, to: backup)
            return backup
        }
        let job = transfers.enqueue([source], to: tree.url("to"), mode: mode, options: settings, undo: nil, conflicts: .replace)
        await job.finished()
        #expect(job.state == .failed && !job.failures.isEmpty && transfers.history.entries.isEmpty)
        #expect(tree.text("from/file") == (mode == .move ? "changed while waiting" : "from/file"))
        #expect(tree.text("to/file") == "to/file" && tree.text("to/file2") == "to/file2")
        #expect(tree.snapshot() == before)
    }

    @Test(arguments: [false, true])
    func aChangedBackupCannotBecomeAnUndoableReplacement(_ installed: Bool) async throws {
        let tree = try TestTree("from/file", "to/file", "to/file2"), env = try IndependentEnvironment()
        let destination = tree.url("to")
        let transfers = queue(env) { from, source, to, name in
            if name == "file", source != "previous" {
                if installed { try ExclusiveRename.native(from, source, to, name) }
                let siblings = try FileManager.default.contentsOfDirectory(at: destination, includingPropertiesForKeys: nil)
                let dir = try #require(siblings.first { $0.lastPathComponent.hasPrefix(".strata-recovery-") })
                try Data("edited version".utf8).write(to: dir.appending(path: "previous"))
                if installed { return }
            }
            throw POSIXError(.ENOTSUP)
        }
        let job = transfers.enqueue([tree.url("from/file")], to: destination, mode: .copy,
                                    options: options, undo: nil, conflicts: .replace)
        await job.finished()
        let name = try #require(tree.snapshot().first { $0.hasSuffix("/previous") })
        #expect(job.state == .failed && transfers.history.entries.isEmpty)
        #expect(job.failures.contains { $0.message.contains(tree.url(name).lexicallyStandardized.path) })
        if installed {
            #expect(tree.text("to/file") == "from/file")
        } else {
            #expect(!TransferEngine.exists(tree.url("to/file")))
        }
        #expect(tree.text(name) == "edited version" && tree.text("from/file") == "from/file")
        #expect(tree.text("to/file2") == "to/file2")
    }
}
