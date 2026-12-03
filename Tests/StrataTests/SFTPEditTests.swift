import Foundation
import Testing
@testable import Strata
@testable import StrataConnections
@testable import StrataFiles
@testable import StrataModel

/// OpenSSH's local subsystem speaks the real SFTP protocol over pipes. Each case owns every name it changes.
struct SFTPEditTests {
    private let files: TestTree
    private let env: IndependentEnvironment
    private let client: SFTPClient
    private let server = RemoteServer(id: UUID().uuidString, kind: .sftp, name: "Fixture", host: "fixture.invalid")

    init() throws {
        files = try TestTree("note", "note.txt", "elsewhere/note", "link -> note.txt")
        env = try IndependentEnvironment()
        client = try SFTPClient(executable: URL(fileURLWithPath: "/usr/libexec/sftp-server"), arguments: ["-d", files.root.path])
    }

    private func checkout(_ name: String = "note") throws -> SFTPEditDocument {
        try SFTPEditDocument.checkout(server: server, path: files.url(name).path, storage: env.storage, client: client, stop: StopFlag())
    }

    @Test func editorReplacementsPublishOnceAndKeepTheDisplacedFileRecoverable() throws {
        defer { client.close() }
        let doc = try checkout(), source = files.url("note")
        #expect(try Data(contentsOf: doc.draft) == Data("note".utf8))
        #expect(try doc.publish(expected: doc.revision, client: client, stop: StopFlag()) == .unchanged)
        try Data("edited".utf8).write(to: doc.draft, options: .atomic)
        let editingOldInode = try FileHandle(forWritingTo: source)
        defer { try? editingOldInode.close() }
        let saved = try doc.publish(expected: doc.revision, client: client, stop: StopFlag())
        guard case let .published(next, backup) = saved else { Issue.record("Expected a published edit"); return }
        #expect(try Data(contentsOf: URL(fileURLWithPath: backup)) == Data("note".utf8))
        try editingOldInode.write(contentsOf: Data("late".utf8))
        #expect(try Data(contentsOf: URL(fileURLWithPath: backup)) == Data("late".utf8))
        #expect(try Data(contentsOf: source) == Data("edited".utf8))
        #expect(try doc.publish(expected: next, client: client, stop: StopFlag()) == .unchanged)
        #expect(try Data(contentsOf: files.url("note.txt")) == Data("note.txt".utf8))
        #expect(try Data(contentsOf: files.url("elsewhere/note")) == Data("elsewhere/note".utf8))
        let receipts = try FileManager.default.contentsOfDirectory(at: doc.draft.deletingLastPathComponent().deletingLastPathComponent(),
                                                                  includingPropertiesForKeys: nil).filter { $0.pathExtension == "json" }
        let receipt = try #require(receipts.first)
        let paths = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: receipt)) as? [String: String])
        #expect(paths["previousVersion"] == backup && paths["server"] == server.address)
    }

    @Test func equalSizeAndTimestampChangesAndLinksAreRefusedBeforePublication() throws {
        defer { client.close() }
        let remote = files.url("note")
        let when: UInt32 = 1_600_000_000
        try client.setTimes(remote.path, access: when, modification: when)
        let doc = try checkout()
        let before = files.snapshot()
        try Data("mine".utf8).write(to: doc.draft, options: .atomic)
        try Data("them".utf8).write(to: remote)
        try client.setTimes(remote.path, access: when, modification: when)
        #expect(throws: (any Error).self) { try doc.publish(expected: doc.revision, client: client, stop: StopFlag()) }
        #expect(try Data(contentsOf: remote) == Data("them".utf8))
        #expect(try Data(contentsOf: doc.draft) == Data("mine".utf8))
        #expect(throws: (any Error).self) { try checkout("link") }
        let stopped = StopFlag()
        stopped.set()
        #expect(throws: (any Error).self) { try doc.publish(expected: doc.revision, client: client, stop: stopped) }
        try FileManager.default.removeItem(at: doc.draft)
        try FileManager.default.createSymbolicLink(at: doc.draft, withDestinationURL: files.url("note.txt"))
        #expect(throws: (any Error).self) { try doc.publish(expected: doc.revision, client: client, stop: StopFlag()) }
        #expect(files.snapshot() == before)
    }

    @Test func occupiedStagingNameSurvivesARefusedExclusiveUpload() throws {
        defer { client.close() }
        let doc = try checkout()
        let original = files.url("note")
        let transaction = SFTPEditTransaction(original: original.path, client: client)
        let staged = URL(fileURLWithPath: transaction.staged)
        let foreign = Data("another writer".utf8)
        let file = try FileHandle(forReadingFrom: doc.draft)
        defer { try? file.close() }
        #expect(throws: SFTPEditRecovery.self) {
            try transaction.publish(stage: {
                try foreign.write(to: staged, options: .withoutOverwriting)
                try client.upload(file, to: transaction.staged, permissions: 0o600, exclusive: true, progress: { _ in }, stop: { false })
                return doc.revision
            }, checkClaim: { Issue.record("An occupied staging name cannot start installation") })
        }
        #expect(try Data(contentsOf: staged) == foreign)
        #expect(try Data(contentsOf: original) == Data("note".utf8))
        #expect(!FileManager.default.fileExists(atPath: transaction.previous))
    }

    @Test func exclusiveUploadSetsPermissionsOnItsHandleWhenTheNameChanges() throws {
        defer { client.close() }
        let staged = files.url("stage"), moved = files.url("moved"), other = files.url("note.txt")
        let input = try FileHandle(forReadingFrom: files.url("note"))
        defer { try? input.close() }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: other.path)
        var movedStage = false
        var replacementError: (any Error)?
        try client.upload(input, to: staged.path, permissions: 0o660, exclusive: true, progress: { _ in
            guard !movedStage else { return }
            movedStage = true
            do {
                try FileManager.default.moveItem(at: staged, to: moved)
                try FileManager.default.createSymbolicLink(at: staged, withDestinationURL: other)
            } catch { replacementError = error }
        }, stop: { false })
        if let replacementError { throw replacementError }
        #expect(try client.lstat(moved.path).permissions.map { $0 & 0o777 } == 0o660)
        #expect(try client.lstat(other.path).permissions.map { $0 & 0o777 } == 0o600)
        #expect(try Data(contentsOf: other) == Data("note.txt".utf8))
    }

    @Test func aThirdWriterDuringInstallationKeepsAllThreeVersions() throws {
        defer { client.close() }
        let path = files.url("note").path
        let transaction = SFTPEditTransaction(original: path, client: client)
        try transaction.prepare()
        try Data("mine".utf8).write(to: URL(fileURLWithPath: transaction.staged))
        #expect(throws: SFTPEditRecovery.self) {
            try transaction.install {
                try Data("third".utf8).write(to: URL(fileURLWithPath: path), options: .withoutOverwriting)
            }
        }
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == Data("third".utf8))
        #expect(try Data(contentsOf: URL(fileURLWithPath: transaction.previous)) == Data("note".utf8))
        #expect(try Data(contentsOf: URL(fileURLWithPath: transaction.staged)) == Data("mine".utf8))
    }
}

extension SFTPEditTests {
    @MainActor @Test func editorEventsCoalesceAndClosureSuppressesLateNetworkReplies() async throws {
        defer { client.close() }
        let doc = try checkout()
        let next = SFTPEditDocument.Revision(digest: Data([1]), attributes: .init())
        let gate = PreviewReadGate<SFTPEditDocument.Save>()
        var revisions: [SFTPEditDocument.Revision] = []
        let session = RemoteEditSession(revision: doc.revision, publish: { revision in
            revisions.append(revision)
            if revisions.count == 1 { return try await gate.read() }
            return .unchanged
        }, update: { _ in })
        session.changed()
        await gate.waitUntilStarted()
        for _ in 0..<20 { session.changed() }
        gate.finish(.success(.published(next, previous: "/backup")))
        await session.work?.value
        #expect(revisions == [doc.revision, next])

        let late = PreviewReadGate<SFTPEditDocument.Save>()
        var reportedFailure = false
        let closing = RemoteEditSession(revision: next, publish: { _ in try await late.read() }, update: {
            if case .failed = $0 { reportedFailure = true }
        })
        closing.changed()
        await late.waitUntilStarted()
        let work = closing.work
        closing.stop()
        await late.waitUntilCancelled()
        late.finish(.failure(POSIXError(.ENOTCONN)))
        await work?.value
        #expect(!reportedFailure && closing.work == nil)
    }
}

extension SFTPEditTests {
    @MainActor @Test func stoppingAndRetryingFromStatusCallbacksBelongToTheirOwnSave() async throws {
        defer { client.close() }
        let doc = try checkout()
        var attempts = 0
        weak var owner: RemoteEditSession?
        let session = RemoteEditSession(revision: doc.revision, publish: { _ in
            attempts += 1
            if attempts == 1 { throw POSIXError(.ENOTCONN) }
            return .unchanged
        }, update: { if case .failed = $0 { owner?.retry() } })
        owner = session
        session.changed()
        await session.work?.value
        await session.work?.value
        #expect(attempts == 2)

        let closing = RemoteEditSession(revision: doc.revision, publish: { _ in
            Issue.record("A closed editor started a save")
            return .unchanged
        }, update: { if case .saving = $0 { owner?.stop() } })
        owner = closing
        closing.changed()
        await closing.work?.value
    }

    @MainActor @Test func theWatcherSeesBothInPlaceEditsAndAtomicEditorSaves() async throws {
        defer { client.close() }
        let doc = try checkout()
        let (events, continuation) = AsyncStream<Data>.makeStream()
        let session = RemoteEditSession(revision: doc.revision, publish: { _ in
            continuation.yield(try Data(contentsOf: doc.draft))
            return .unchanged
        }, update: { _ in })
        defer { session.stop(); continuation.finish() }
        try session.watch(doc.draft)
        for (contents, options): (String, Data.WritingOptions) in [("first save", []), ("replacement save", .atomic)] {
            let bytes = Data(contents.utf8)
            try bytes.write(to: doc.draft, options: options)
            let observed = await OwnThread.value(within: .seconds(8), otherwise: false) {
                for await value in events where value == bytes { return true }
                return false
            }
            try #require(observed)
        }
    }

    @Test func replacingTheWorkingDirectoryCannotRedirectAnUploadOrUnopenedDraftCleanup() async throws {
        defer { client.close() }
        let doc = try checkout(), work = doc.draft.deletingLastPathComponent()
        try FileManager.default.moveItem(at: work, to: work.deletingLastPathComponent().appending(path: "retained"))
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: false)
        try Data("replacement".utf8).write(to: doc.draft)
        #expect(throws: (any Error).self) { try doc.publish(expected: doc.revision, client: client, stop: StopFlag()) }
        await doc.discardUnopened()
        #expect(try Data(contentsOf: doc.draft) == Data("replacement".utf8))
        #expect(try Data(contentsOf: files.url("note")) == Data("note".utf8))
    }
}

extension SFTPEditTests {
    @Test func unopenedDraftCleanupLeavesAReplacement() async throws {
        defer { client.close() }
        let doc = try checkout()
        let replacement = Data("replacement".utf8)
        try replacement.write(to: doc.draft, options: .atomic)
        await doc.discardUnopened()
        #expect(try Data(contentsOf: doc.draft) == replacement)
        let another = try checkout()
        await another.discardUnopened()
        #expect(!FileManager.default.fileExists(atPath: another.draft.path))
        #expect(try Data(contentsOf: doc.draft) == replacement)
    }
}
