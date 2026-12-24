import AppKit
import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import Strata
@testable import StrataFiles
@testable import StrataModel
@testable import StrataQueue
@testable import StrataSearch
@testable import StrataTheme

struct StorageMigrationTests {
    private let key = SymmetricKey(data: Data(repeating: 3, count: 32))

    private func current(_ tree: TestTree) -> SecureStorage.Context {
        SecureStorage.Context(applicationSupport: tree.root, cacheRoot: tree.url("Caches")) { [key] in key }
    }

    private func legacy(_ tree: TestTree) -> SecureStorage.Context {
        SecureStorage.Context(directory: tree.url("Strata"), caches: tree.url("Caches/dev.strata.app"), key: key)
    }

    private func migrate(_ storage: SecureStorage.Context) throws {
        try StorageMigration(storage: storage).run()
    }

    @Test func aConcurrentUpgradeRefusesStartupUntilItCanSafelyRetry() async throws {
        let tree = try TestTree("Strata/neighbor")
        let old = legacy(tree), storage = current(tree)
        try old.write(Data("[]".utf8), to: old.url("history.sealed"))
        let original = try Data(contentsOf: old.url("history.sealed"))
        let other = try MigrationFolder(storage.directory)
        try other.lock()
        let before = tree.snapshot()
        let launch = Task {
            await OwnThread.run { Result { try StorageMigration.prepare(storage) } }
        }
        // Release the other process's lock even if a regression makes startup wait on it.
        let result = await OwnThread.value(within: .seconds(5), otherwise: nil) { await launch.value }
        other.unlock()
        _ = await launch.value
        let attempt = try #require(result)
        #expect(throws: POSIXError(.EAGAIN)) { _ = try attempt.get() }
        #expect(tree.snapshot() == before)

        let ready = current(tree)
        try StorageMigration.prepare(ready)
        #expect(try Data(contentsOf: ready.url("history.sealed")) == original)
        #expect(!tree.snapshot().contains("Strata/history.sealed"))
        #expect(tree.text("Strata/neighbor") == "Strata/neighbor")
    }

    @Test(arguments: [false, true])
    func aFailedStartupOnlyOpensTheStoreAfterAnExplicitRetry(_ retry: Bool) throws {
        _ = NSApplication.shared
        let tree = try TestTree("dev.strata.app", "Strata/neighbor", "Caches/dev.strata.app/thumbnail")
        let before = tree.snapshot()
        var attempts = 0, prompts = 0
        let storage = StorageStartup.open {
            attempts += 1
            let candidate = current(tree)
            try StorageMigration.prepare(candidate)
            return candidate
        } retry: { error in
            prompts += 1
            let alert = StorageStartup.alert(for: error)
            #expect(alert.informativeText == error.localizedDescription)
            #expect(alert.buttons.count == 2 && alert.buttons.last?.keyEquivalent == "\u{1B}")
            #expect(tree.snapshot() == before)
            guard retry, prompts == 1 else { return false }
            // The user moved the file that occupied the data folder's name.
            do { try FileManager.default.moveItem(at: tree.url("dev.strata.app"), to: tree.url("parked")) }
            catch { Issue.record(error); return false }
            return true
        }
        #expect(prompts == 1 && attempts == (retry ? 2 : 1))
        if retry {
            #expect(storage?.directory.path == tree.url("dev.strata.app").path)
            #expect(tree.text("parked") == "dev.strata.app")
            #expect(tree.text("Strata/neighbor") == "Strata/neighbor")
        } else {
            #expect(storage == nil && tree.snapshot() == before)
        }
    }

    @Test func freshInstallUsesTheBundleIDAndNeverAdoptsLaterLegacyFiles() async throws {
        let tree = try TestTree("Caches/dev.strata.app/thumbnail")
        let calls = Mutex(0)
        let storage = SecureStorage.Context(applicationSupport: tree.root, cacheRoot: tree.url("Caches")) {
            calls.withLock { $0 += 1 }
            return nil
        }
        try migrate(storage)
        #expect(storage.directory.path == tree.url("dev.strata.app").path)
        #expect(storage.themes.path == tree.url("dev.strata.app/Themes").path)
        #expect(storage.caches.path == tree.url("Caches/dev.strata.app").path)
        #expect(!tree.snapshot().contains("Strata/"))
        let copies = try IndependentEnvironment().services.copies
        let history = await OwnThread.run { OperationLog(storage: storage, copies: copies) }
        #expect(history.storage === storage && history.entries.isEmpty)
        #expect(calls.withLock { $0 } == 0)
        let old = legacy(tree)
        try old.write(Data("[]".utf8), to: old.url("history.sealed"))
        try migrate(current(tree))
        #expect(calls.withLock { $0 } == 0)
        #expect(tree.text("Caches/dev.strata.app/thumbnail") == "Caches/dev.strata.app/thumbnail")
        #expect(!tree.snapshot().contains("dev.strata.app/history.sealed"))
        #expect(old.read(old.url("history.sealed")) == Data("[]".utf8))
    }

    @Test func historySurvivesAKeychainFailureAndDoesNotReturnAfterClearing() throws {
        let tree = try TestTree("kept", "Strata/history.sealed.bak", "another/Strata/history.sealed")
        let old = legacy(tree), env = try IndependentEnvironment()
        let history = OperationLog(storage: old, copies: env.services.copies)
        let url = tree.url("kept")
        let id = try #require(history.recordCreate("Copy", [url], fileIdentities: LandedFiles([url]).savedKeys))
        OperationLog.waitForWrites()
        let original = try Data(contentsOf: old.url("history.sealed"))
        let locked = SecureStorage.Context(applicationSupport: tree.root, cacheRoot: tree.url("Caches")) { nil }
        #expect(throws: SecureStorage.Failure.self) { try migrate(locked) }
        try StorageMigration.prepare(locked)
        #expect(try Data(contentsOf: old.url("history.sealed")) == original)
        #expect(!tree.snapshot().contains("dev.strata.app/history.sealed"))

        let storage = current(tree)
        try migrate(storage)
        #expect(try Data(contentsOf: storage.url("history.sealed")) == original)
        let reopened = OperationLog(storage: storage, copies: env.services.copies)
        #expect(reopened.entries.map(\.id) == [id])
        reopened.clear()
        OperationLog.waitForWrites()
        try original.write(to: old.url("history.sealed"))
        let cleared = try Data(contentsOf: storage.url("history.sealed"))
        try migrate(current(tree))
        #expect(try Data(contentsOf: storage.url("history.sealed")) == cleared)
        #expect(OperationLog(storage: storage, copies: env.services.copies).entries.isEmpty)
        #expect(tree.text("kept") == "kept" && tree.text("Strata/history.sealed.bak") == "Strata/history.sealed.bak")
        #expect(tree.text("another/Strata/history.sealed") == "another/Strata/history.sealed")
    }

    @Test func historyAcceptsAFullLogButLeavesOversizedArraysInPlace() throws {
        let tree = try TestTree("kept")
        let old = legacy(tree), storage = current(tree)
        let history = old.url("history.sealed")
        // Both 0.8.16 and 0.9.0 keep at most 500 entries, even for large transfers.
        let entries = (0..<500).map { _ in
            OperationLog.Entry(name: "Copy", kind: .create, moves: [], created: [tree.url("kept").path], fileIdentities: [:])
        }
        let full = try JSONEncoder().encode(entries)
        var oversized = Data(full.dropLast())
        oversized.append(Data(",null]".utf8))
        try old.write(oversized, to: history)
        let original = try Data(contentsOf: history)
        let count = OperationLog.readEntries(from: history, storage: old).count
        #expect(count == 0)
        try StorageMigration.prepare(storage)
        #expect(!tree.snapshot().contains("dev.strata.app/history.sealed"))
        #expect(try Data(contentsOf: history) == original)

        let upgrade = try TestTree()
        let source = legacy(upgrade), destination = current(upgrade)
        try source.write(full, to: source.url("history.sealed"))
        try StorageMigration.prepare(destination)
        let imported = OperationLog.readEntries(from: destination.url("history.sealed"), storage: destination)
        #expect(imported.map(\.id) == entries.map(\.id))
        #expect(tree.text("kept") == "kept")
    }

    @Test func customThemesAreCopiedOnceAndAnOpenEditKeepsItsPath() async throws {
        let draft = "Strata/Remote Edits/" + UUID().uuidString + "/Work/draft"
        let tree = try TestTree(draft, "Strata/other-app/settings", "Strata/Themes/unknown.json", "Strata/Themes/link.json -> ../other-app/settings")
        let storage = current(tree)
        let source = tree.url("Strata/Themes/meadow.json"), target = storage.themes.appending(path: "meadow.json")
        let theme = try ThemeFixture.file()
        try theme.data.write(to: source)
        let editor = try FileHandle(forWritingTo: tree.url(draft))
        let original = try #require(FileIdentity.read(tree.url(draft).path))
        try migrate(storage)
        try editor.truncate(atOffset: 0)
        try editor.write(contentsOf: Data("edited".utf8))
        try editor.close()
        #expect(FileIdentity.read(tree.url(draft).path) == original)
        #expect(tree.text(draft) == "edited")
        try Data("saved by replacement".utf8).write(to: tree.url(draft), options: .atomic)
        #expect(tree.text(draft) == "saved by replacement")
        #expect(!tree.snapshot().contains("dev.strata.app/Remote Edits/"))
        #expect(storage.url("Remote Edits", isDirectory: true).path == tree.url("dev.strata.app/Remote Edits").path)
        #expect(TestTree.listing(of: storage.themes) == [theme.name])
        let themes = UserThemes(folder: storage.themes, besides: [.system] + ThemeCatalog.bundled)
        #expect(await themes.read())
        #expect(themes.themes.map(\.rawValue) == ["meadow"])
        try Data("edited palette".utf8).write(to: target)
        try migrate(current(tree))
        #expect(try Data(contentsOf: target) == Data("edited palette".utf8))
        #expect(try Data(contentsOf: source) == theme.data)
        try FileManager.default.removeItem(at: target)
        try migrate(current(tree))
        #expect(TestTree.listing(of: storage.themes).isEmpty)
        #expect(tree.text("Strata/other-app/settings") == "Strata/other-app/settings")
        #expect(tree.text("Strata/Themes/unknown.json") == "Strata/Themes/unknown.json")
    }

    @Test func existingFilesWinAndDisposableIndexesStayOutsideTheNewStore() async throws {
        let tree = try TestTree("Strata/semantic/index.sealed", "Strata/" + IndexPersistence.cacheName,
                                "Strata/Themes/", "dev.strata.app/Themes/meadow.json", "dev.strata.app/history.sealed")
        let env = try IndependentEnvironment(), old = legacy(tree), storage = current(tree)
        try old.write(Data("[]".utf8), to: old.url("history.sealed"))
        try ThemeFixture.file().data.write(to: tree.url("Strata/Themes/meadow.json"))
        let before = tree.snapshot()
        try migrate(storage)
        let index = FileIndex(storage: storage, copies: env.services.copies, preferences: env.preferences)
        let config = await index.currentConfig()
        #expect(config.excluded.contains(storage.directory.path))
        #expect(config.excluded.contains(old.directory.path))
        #expect(config.file.path == tree.url("dev.strata.app/" + IndexPersistence.cacheName).path)
        #expect(tree.text("dev.strata.app/history.sealed") == "dev.strata.app/history.sealed")
        #expect(tree.text("dev.strata.app/Themes/meadow.json") == "dev.strata.app/Themes/meadow.json")
        #expect(tree.snapshot().filter { !$0.contains("/.migrated-") } == before)
    }

    @Test func invalidHistoryCannotBlockAnIndependentThemeOrChangeAnotherAppsFiles() throws {
        for kind in ["foreign", "truncated", "wrong key", "wrong name", "bad JSON", "unsupported"] {
            let tree = try TestTree("Strata/Themes/", "Strata/history.sealed", "Strata/Documents/other")
            let old = legacy(tree), history = old.url("history.sealed")
            switch kind {
            case "truncated":
                try old.write(Data("[]".utf8), to: history)
                try Data(contentsOf: history).dropLast().write(to: history)
            case "wrong key":
                let other = SecureStorage.Context(directory: old.directory, caches: old.caches, key: SymmetricKey(size: .bits256))
                try other.write(Data("[]".utf8), to: history)
            case "wrong name":
                try old.write(Data("[]".utf8), to: old.url("other.sealed"))
                try Data(contentsOf: old.url("other.sealed")).write(to: history)
            case "bad JSON": try old.write(Data("{".utf8), to: history)
            case "unsupported": try old.write(Data("[{}]".utf8), to: history)
            default: break
            }
            let theme = try ThemeFixture.file()
            try theme.data.write(to: tree.url("Strata/Themes/" + theme.name))
            let bytes = try Data(contentsOf: history), before = TestTree.listing(of: old.directory)
            let storage = current(tree)
            try migrate(storage)
            #expect(try Data(contentsOf: history) == bytes)
            #expect(!tree.snapshot().contains("dev.strata.app/history.sealed"))
            #expect(TestTree.listing(of: old.directory) == before)
            #expect(TestTree.listing(of: storage.themes) == [theme.name])
            #expect(tree.text("Strata/Documents/other") == "Strata/Documents/other")
        }
    }
}

extension StorageMigrationTests {
    private func upload(_ name: String, tree: TestTree, in storage: SecureStorage.Context) async throws -> UploadTicket {
        let server = RemoteServer(id: UUID().uuidString, kind: .s3, name: "test", host: "storage.example", bucket: "bucket",
                                  region: "auto", accessKeyID: "test12345")
        let source = tree.url(name)
        try Data().write(to: source, options: .withoutOverwriting)
        let handle = try FileHandle(forWritingTo: source)
        try handle.truncate(atOffset: UInt64(S3Client.multipartThreshold))
        try handle.close()
        let folder = tree.url("copies").appending(path: server.id)
        let tickets = UploadTickets(storage: storage)
        return try #require(try await tickets.create(source: source, folder: folder, server: server,
                                                     destination: "/" + source.lastPathComponent, mayReplace: false))
    }

    private func recordPart(_ ticket: UploadTicket, in storage: SecureStorage.Context) throws -> UUID {
        let lease = try UploadTickets(storage: storage).journal(for: ticket).lease(for: ["object"])
        let publication = UUID()
        try lease.save(UploadReceipt(publicationID: publication, uploadID: "paused", fingerprint: ticket.fingerprint,
                                     partSize: 8 << 20, destinationETag: nil))
        return publication
    }

    @Test(arguments: [false, true])
    func restartKeepsTheOriginalUploadAndNeverRestoresItTwice(_ interrupted: Bool) async throws {
        let tree = try TestTree("Strata/Uploads/lock-AA", "Strata/UploadJobs/other")
        let old = legacy(tree), storage = current(tree), env = try IndependentEnvironment()
        let ticket = try await upload("backup", tree: tree, in: old)
        let unstarted = try await upload("other", tree: tree, in: old)
        let publication = try recordPart(ticket, in: old)
        let receipt = "Uploads/" + ticket.id.uuidString
        if interrupted {
            // State just after preparing the receipt, before publishing the ticket.
            try FileManager.default.linkItem(at: old.url(receipt), to: storage.url(receipt))
        }
        try migrate(storage)
        let restored = UploadTickets(storage: storage)
        let pending = try await restored.pending()
        #expect(Set(pending.map(\.id)) == [ticket.id, unstarted.id])
        #expect(try await UploadTickets(storage: old).pending().isEmpty)
        #expect(!tree.snapshot().contains("Strata/" + receipt))
        let journal = restored.journal(for: ticket)
        #expect(try journal.lease(for: ["object"]).read()?.publicationID == publication)
        #expect(throws: S3Error.self) { _ = try journal.lease(for: ["different"]).read() }
        #expect(try restored.journal(for: unstarted).lease(for: ["object"]).read() == nil)
        let queue = TransferQueue(preferences: env.preferences, history: OperationLog(storage: storage, copies: env.services.copies),
                                  copies: env.services.copies)
        try await queue.restoreUploads(files: env.services.remote.files)
        try await queue.restoreUploads(files: env.services.remote.files)
        #expect(queue.jobs.count == 2 && queue.jobs.allSatisfy { ($0 as? RemoteUploadJob)?.canResume == true })
        try await restored.remove(ticket)
        try await restored.remove(unstarted)
        try migrate(current(tree))
        #expect(try await restored.pending().isEmpty)
        #expect(!tree.snapshot().contains("dev.strata.app/" + receipt))
        #expect(tree.text("Strata/Uploads/lock-AA") == "Strata/Uploads/lock-AA")
        #expect(tree.text("Strata/UploadJobs/other") == "Strata/UploadJobs/other")
    }

    @Test func aMigratedTicketReopensWhenTheDirectoryListingUsesAnotherPathSpelling() async throws {
        let tree = try TestTree()
        let old = legacy(tree)
        let ticket = try await upload("paused", tree: tree, in: old)
        let publication = try recordPart(ticket, in: old)
        // A listing resolves /var to /private/var and folds repeated separators.
        let support = URL(filePath: tree.root.lexicallyStandardized.path + "//", directoryHint: .isDirectory)
        let storage = SecureStorage.Context(applicationSupport: support, cacheRoot: tree.url("Caches")) { [key] in key }
        try migrate(storage)
        let tickets = UploadTickets(storage: storage)
        #expect(try await tickets.pending().map(\.id) == [ticket.id])
        #expect(try tickets.journal(for: ticket).lease(for: ["object"]).read()?.publicationID == publication)
    }

    @Test func aBusyUploadWaitsForRelaunchWithoutHidingOtherRecords() async throws {
        let tree = try TestTree("Strata/Themes/")
        let old = legacy(tree), storage = current(tree)
        try ThemeFixture.file().data.write(to: tree.url("Strata/Themes/meadow.json"))
        let busy = try await upload("paused", tree: tree, in: old)
        let ready = try await upload("ready", tree: tree, in: old)
        let active = UploadTickets(storage: old).journal(for: busy)
        _ = try withExtendedLifetime(active.lease(for: ["object"])) {
            #expect(throws: POSIXError.self) { try migrate(storage) }
            try StorageMigration.prepare(storage)
        }
        let pending = UploadTickets(storage: storage)
        #expect(try await pending.pending().map(\.id) == [ready.id])
        #expect(TestTree.listing(of: storage.themes) == ["meadow.json"])
        try await pending.remove(ready)
        try FileManager.default.removeItem(at: storage.themes.appending(path: "meadow.json"))
        try migrate(current(tree))
        #expect(try await pending.pending().map(\.id) == [busy.id])
        #expect(TestTree.listing(of: storage.themes).isEmpty)
        #expect(try await UploadTickets(storage: old).pending().isEmpty)
        #expect(tree.snapshot().contains("Strata/Themes/meadow.json"))
    }

    @Test func invalidOrUnrelatedReceiptsNeverRestartAnUploadFromScratch() async throws {
        let tree = try TestTree("neighbor")
        let old = legacy(tree), storage = current(tree)
        let valid = try await upload("valid", tree: tree, in: old)
        let corrupt = try await upload("corrupt", tree: tree, in: old)
        let wrong = try await upload("wrong", tree: tree, in: old)
        let link = try await upload("link", tree: tree, in: old)
        let fake = try await upload("fake", tree: tree, in: old)
        let orphan = try await upload("orphan", tree: tree, in: old)
        try Data("incomplete".utf8).write(to: old.url("Uploads/" + corrupt.id.uuidString))
        try UploadTickets(storage: old).journal(for: wrong).lease(for: ["object"]).save(
            UploadReceipt(publicationID: UUID(), uploadID: "other", fingerprint: valid.fingerprint,
                          partSize: 8 << 20, destinationETag: nil))
        try FileManager.default.createSymbolicLink(at: old.url("Uploads/" + link.id.uuidString), withDestinationURL: tree.url("neighbor"))
        try old.write(JSONEncoder().encode(valid), to: UploadJournal.ticketURL(fake.id, in: old))
        try Data("destination".utf8).write(to: storage.url("Uploads/" + orphan.id.uuidString))
        try migrate(storage)
        #expect(try await UploadTickets(storage: storage).pending().map(\.id) == [valid.id])
        #expect(tree.text("dev.strata.app/Uploads/" + orphan.id.uuidString) == "destination")
        #expect(tree.text("neighbor") == "neighbor")
        #expect(tree.text("Strata/Uploads/" + corrupt.id.uuidString) == "incomplete")
        for ticket in [corrupt, wrong, link, fake, orphan] {
            #expect(tree.snapshot().contains("Strata/UploadJobs/" + ticket.id.uuidString))
        }
    }
}

extension StorageMigrationTests {
    private func replace(in tree: TestTree, storage: SecureStorage.Context, environment: IndependentEnvironment) async throws -> OperationLog.Entry {
        let history = OperationLog(storage: storage, copies: environment.services.copies)
        let queue = TransferQueue(preferences: environment.preferences, history: history, copies: environment.services.copies)
        var options = TransferEngine.Options(verify: true, clone: false)
        options.moveToTrash = { _ in throw CocoaError(.fileWriteUnknown) }
        let job = queue.enqueue([tree.url("from/file")], to: tree.url("to"), mode: .copy,
                                options: options, undo: nil, conflicts: .replace)
        await job.finished()
        try #require(job.state == .finished && job.failures.isEmpty)
        OperationLog.waitForWrites()
        return try #require(history.entries.last)
    }

    @Test func aLeasedReplacementCanStillBeUndoneAfterTheNextLaunch() async throws {
        let tree = try TestTree("from/file", "to/file", "to/file2", "elsewhere/file")
        let old = legacy(tree), storage = current(tree), env = try IndependentEnvironment()
        let entry = try await replace(in: tree, storage: old, environment: env)
        let recovery = ReplacementRecovery(storage: old)
        let pair = try #require(entry.replacements.first)
        let backup = URL(fileURLWithPath: pair.to)
        let id = try #require(ReplacementRecovery.id(for: backup))
        let receipt = "Replacements/" + id.uuidString
        do {
            let access = try await recovery.access(for: entry.replacements)
            _ = withExtendedLifetime(access) {
                #expect(throws: POSIXError.self) { try migrate(storage) }
            }
        }
        #expect(!tree.snapshot().contains("dev.strata.app/" + receipt))
        #expect(tree.text("to/file") == "from/file")
        // A crash between preparing the lock and moving the receipt.
        try FileManager.default.linkItem(at: old.url(receipt + ".lock"), to: storage.url(receipt + ".lock"))
        try migrate(current(tree))
        let history = OperationLog(storage: storage, copies: env.services.copies)
        let migrated = try #require(history.entries.first)
        #expect(migrated.id == entry.id)
        #expect(await history.canUndo(migrated))
        try await history.undo(migrated, undoManager: nil)
        #expect(tree.text("to/file") == "to/file" && tree.text("from/file") == "from/file")
        #expect(tree.text("to/file2") == "to/file2" && tree.text("elsewhere/file") == "elsewhere/file")
        #expect(!tree.snapshot().contains("Strata/" + receipt))
        #expect(!tree.snapshot().contains("Strata/" + receipt + ".lock"))
    }

    @Test(arguments: [false, true])
    func interruptedReplacementKeepsTheOriginalAndAnyNewOccupant(_ occupied: Bool) async throws {
        let tree = try TestTree("from/file", "to/file", "unrelated")
        let old = legacy(tree), storage = current(tree), env = try IndependentEnvironment()
        let entry = try await replace(in: tree, storage: old, environment: env)
        let pair = try #require(entry.replacements.first)
        let backup = URL(fileURLWithPath: pair.to)
        let id = try #require(ReplacementRecovery.id(for: backup))
        let name = "Replacements/" + id.uuidString
        let saved = try #require(old.read(old.url(name)))
        var receipt = try #require(JSONSerialization.jsonObject(with: saved) as? [String: Any])
        receipt["committed"] = false
        try old.write(JSONSerialization.data(withJSONObject: receipt), to: old.url(name))
        let fake = "Replacements/" + UUID().uuidString
        try old.write(saved, to: old.url(fake))
        try Data().write(to: old.url(fake + ".lock"))
        try FileManager.default.moveItem(at: tree.url("to/file"), to: tree.url("staged"))
        if occupied { try Data("someone else".utf8).write(to: tree.url("to/file")) }
        try migrate(storage)
        #expect(!tree.snapshot().contains("dev.strata.app/" + fake))
        #expect(old.read(old.url(fake)) == saved)
        #expect(try String(contentsOf: backup, encoding: .utf8) == "to/file")
        let recovery = ReplacementRecovery(storage: storage)
        let attention = await recovery.expire()
        if occupied {
            #expect(attention.map(\.path) == [backup.path])
            #expect(try String(contentsOf: backup, encoding: .utf8) == "to/file")
            #expect(tree.text("to/file") == "someone else")
        } else {
            #expect(attention.isEmpty && tree.text("to/file") == "to/file")
            #expect(!tree.snapshot().contains("dev.strata.app/" + name))
        }
        #expect(tree.text("unrelated") == "unrelated" && tree.text("staged") == "from/file")
    }

    @Test func migrationNeverFollowsRedirectedRootsOrChildFolders() async throws {
        let tree = try TestTree("outside/Themes/", "Strata -> outside")
        let file = try ThemeFixture.file()
        try file.data.write(to: tree.url("outside/Themes/meadow.json"))
        let before = TestTree.listing(of: tree.url("outside"))
        try migrate(current(tree))
        #expect(!tree.snapshot().contains("dev.strata.app/Themes/meadow.json"))
        let env = try IndependentEnvironment()
        let index = FileIndex(storage: current(tree), copies: env.services.copies, preferences: env.preferences)
        let config = await index.currentConfig()
        #expect(!config.excluded.contains(tree.url("outside").path))
        #expect(TestTree.listing(of: tree.url("outside")) == before)
        for link in ["Strata/Themes", "dev.strata.app/Themes", "dev.strata.app"] {
            let redirected = try TestTree("outside/neighbor", link + " -> outside")
            if link == "Strata/Themes" {
                try file.data.write(to: redirected.url("outside/meadow.json"))
            } else {
                try redirected.add(["Strata/Themes/"])
                try file.data.write(to: redirected.url("Strata/Themes/meadow.json"))
            }
            let initial = TestTree.listing(of: redirected.url("outside"))
            #expect(throws: POSIXError.self) { try migrate(current(redirected)) }
            #expect(TestTree.listing(of: redirected.url("outside")) == initial)
            #expect(redirected.text("outside/neighbor") == "outside/neighbor")
            #expect(!redirected.snapshot().contains("dev.strata.app/Themes/meadow.json"))
        }
        #expect(tree.snapshot().contains("Strata -> outside"))
    }

    @Test func replacedSourcesAndLateDestinationsStayUntouched() throws {
        let tree = try TestTree("old/history.sealed", "new/", "replaced", "neighbor")
        let source = try MigrationFolder(tree.url("old")), target = try MigrationFolder(tree.url("new"))
        let file = try #require(try source.file("history.sealed", limit: 256))
        try FileManager.default.moveItem(at: tree.url("old/history.sealed"), to: tree.url("kept"))
        try FileManager.default.moveItem(at: tree.url("replaced"), to: tree.url("old/history.sealed"))
        #expect(throws: POSIXError.self) { try file.move(to: target) }
        #expect(throws: POSIXError.self) { try file.withCompanion(in: target) { Issue.record("Replaced file accepted") } }
        #expect(TestTree.listing(of: tree.url("new")).isEmpty)
        let other = try #require(try source.file("history.sealed", limit: 256))
        try tree.add(["new/history.sealed", "new/palette.json -> ../neighbor"])
        let before = tree.snapshot()
        #expect(throws: POSIXError.self) { try other.move(to: target) }
        #expect(throws: POSIXError.self) { try other.withCompanion(in: target) { Issue.record("Occupied destination accepted") } }
        #expect(throws: POSIXError.self) { try target.publish(Data(), named: "palette.json") }
        #expect(tree.snapshot() == before)
        #expect(tree.text("neighbor") == "neighbor" && tree.text("new/history.sealed") == "new/history.sealed")
        #expect(tree.text("old/history.sealed") == "replaced" && tree.text("kept") == "old/history.sealed")
    }
}

extension StorageMigrationTests {
    @Test func aLaterLaunchRefusesAStoreRedirectedOutsideTheApp() throws {
        for name in ["UploadJobs", "Uploads", "Replacements", "Remote Edits", "semantic"] {
            let tree = try TestTree("outside/neighbor")
            try migrate(current(tree))
            try tree.add(["dev.strata.app/" + name + " -> outside"])
            let before = tree.snapshot()
            #expect(throws: POSIXError.self) { try StorageMigration.prepare(current(tree)) }
            #expect(tree.text("outside/neighbor") == "outside/neighbor")
            #expect(tree.snapshot() == before)
        }
    }

    @Test(arguments: ["dev.strata.app", "dev.strata.app/UploadJobs"])
    func startupRefusesARedirectionDuringKeychainAccess(_ folder: String) throws {
        let tree = try TestTree("outside/neighbor", folder + "/")
        let old = legacy(tree)
        try old.write(Data("[]".utf8), to: old.url("history.sealed"))
        let original = try Data(contentsOf: old.url("history.sealed"))
        let destination = tree.url(folder), parked = tree.url("parked"), outside = tree.url("outside")
        let storage = SecureStorage.Context(applicationSupport: tree.root, cacheRoot: tree.url("Caches")) { [key] in
            // A Keychain prompt can outlive the folder the app checked before asking.
            do {
                try FileManager.default.moveItem(at: destination, to: parked)
                try FileManager.default.createSymbolicLink(at: destination, withDestinationURL: outside)
                return key
            } catch { Issue.record(error); return nil }
        }
        #expect(throws: POSIXError.self) { try StorageMigration.prepare(storage) }
        #expect(TestTree.listing(of: outside) == ["neighbor"])
        #expect(tree.text("outside/neighbor") == "outside/neighbor")
        #expect(TestTree.listing(of: parked).isEmpty)
        #expect(try Data(contentsOf: old.url("history.sealed")) == original)
    }

    @Test func aFailedPublicationLeavesTheOldPairIntactForRetry() throws {
        let tree = try TestTree("old/job", "old/receipt", "new/", "neighbor")
        let old = try MigrationFolder(tree.url("old")), target = try MigrationFolder(tree.url("new"))
        let job = try #require(try old.file("job", limit: 32))
        let receipt = try #require(try old.file("receipt", limit: 32))
        #expect(throws: POSIXError.self) {
            try receipt.withCompanion(in: target) { throw POSIXError(.ENOSPC) }
        }
        #expect(tree.text("old/job") == "old/job" && tree.text("old/receipt") == "old/receipt")
        #expect(tree.text("new/job") == nil && tree.text("new/receipt") == "old/receipt")
        try receipt.withCompanion(in: target) { try job.move(to: target) }
        #expect(tree.snapshot() == ["neighbor", "new/", "new/job", "new/receipt", "old/"])
        #expect(tree.text("new/job") == "old/job" && tree.text("new/receipt") == "old/receipt")
        #expect(tree.text("neighbor") == "neighbor")
    }

    @Test func noMigrationThroughASpecialFileOrAnOversizedRecord() throws {
        let tree = try TestTree("Strata/Themes/", "Strata/UploadJobs/", "neighbor")
        let old = legacy(tree), storage = current(tree)
        let pipe = old.url("history.sealed")
        try #require(mkfifo(pipe.path, 0o600) == 0)
        let over = try ThemeFixture.file()
        var bytes = over.data
        bytes.append(Data(repeating: 32, count: ThemeCatalog.maximumBytes + 1 - bytes.count))
        try bytes.write(to: old.url("Themes/" + over.name))
        let good = try ThemeFixture.file(id: "valid", name: "Valid", order: 151)
        try good.data.write(to: old.url("Themes/" + good.name))
        let oversized = old.url("UploadJobs/" + UUID().uuidString)
        try Data().write(to: oversized)
        let handle = try FileHandle(forWritingTo: oversized)
        try handle.truncate(atOffset: (1 << 20) + 1)
        try handle.close()
        let jobs = try MigrationFolder(oversized.deletingLastPathComponent())
        #expect(try jobs.file(oversized.lastPathComponent, limit: 1 << 20) == nil)
        #expect(try jobs.file(oversized.lastPathComponent, limit: (1 << 20) + 1) != nil)
        let before = TestTree.listing(of: old.directory)
        try migrate(storage)
        #expect(TestTree.listing(of: old.directory) == before)
        #expect(!tree.snapshot().contains("dev.strata.app/history.sealed"))
        #expect(!tree.snapshot().contains("dev.strata.app/UploadJobs/"))
        #expect(TestTree.listing(of: storage.themes) == [good.name])
        #expect(tree.text("neighbor") == "neighbor")
    }

    @Test func anExistingPaletteKeepsItsNameAndOrderEvenWhenAnOlderFileSortsFirst() throws {
        let tree = try TestTree("Strata/Themes/", "dev.strata.app/Themes/")
        let old = legacy(tree), storage = current(tree)
        let newer = try ThemeFixture.file(id: "zulu", name: "Sea", order: 160)
        let earlier = try ThemeFixture.file(id: "alpha", name: "Sea", order: 150)
        let valid = try ThemeFixture.file(id: "bravo", name: "Sun", order: 170)
        try newer.data.write(to: storage.themes.appending(path: newer.name))
        for theme in [earlier, valid] { try theme.data.write(to: old.url("Themes/" + theme.name)) }
        try migrate(storage)
        #expect(TestTree.listing(of: storage.themes) == [valid.name, newer.name])
        #expect(try Data(contentsOf: storage.themes.appending(path: newer.name)) == newer.data)
        #expect(try Data(contentsOf: tree.url("Strata/Themes/" + earlier.name)) == earlier.data)
    }
}
