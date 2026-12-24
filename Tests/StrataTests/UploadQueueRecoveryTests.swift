import Foundation
import Synchronization
import Testing
@testable import Strata
@testable import StrataConnections
@testable import StrataFiles
@testable import StrataQueue

struct UploadQueueRecoveryTests {
    @Test func unrelatedTicketsAcquireIndependentLeasesAndRetiredTicketsCannotRestart() throws {
        let environment = try IndependentEnvironment()
        let first = try #require(UUID(uuidString: "A0000000-0000-0000-0000-000000000001"))
        let second = try #require(UUID(uuidString: "A0000000-0000-0000-0000-000000000002"))
        func create(_ id: UUID) throws -> UploadJournal {
            try environment.storage.write(Data([1]), to: UploadJournal.ticketURL(id, in: environment.storage))
            return UploadJournal(storage: environment.storage, owner: id, mayReplace: false, requiresTicket: true)
        }
        let a = try create(first), b = try create(second)
        let firstLease = try a.lease(for: ["a"])
        try withExtendedLifetime(firstLease) {
            #expect(throws: (any Error).self) { _ = try a.lease(for: ["a"]) }
            _ = try b.lease(for: ["b"])
            #expect(try b.retire(onlyIfUnstarted: true))
            #expect(throws: CancellationError.self) { _ = try b.lease(for: ["b"]) }
        }
    }

    @Test func reopeningShowsOnePausedTransferAndRefusesAChangedSourceBeforeConnecting() async throws {
        let environment = try IndependentEnvironment()
        let tree = try TestTree("backup")
        let source = tree.url("backup")
        let handle = try FileHandle(forWritingTo: source)
        try handle.truncate(atOffset: 32 << 20)
        try handle.close()
        let server = RemoteServer(id: UUID().uuidString, kind: .s3, name: "test", host: "storage.example", bucket: "bucket",
                                  region: "auto", accessKeyID: "test12345")
        let folder = tree.url("copies").appending(path: server.id)
        let store = RemoteCopyStore(root: tree.url("copies")) { $0 == server.id ? server : nil }
        let connections = Mutex(0)
        let files = RemoteFiles(copies: store, backends: { _ in
            connections.withLock { $0 += 1 }
            throw RemoteError.unknownServer
        })
        let original = UploadTickets(storage: environment.storage)
        let ticket = try #require(try await original.create(source: source, folder: folder, server: server,
                                                           destination: "/" + source.lastPathComponent, mayReplace: false))
        let queue = environment.services.transfers
        try await queue.restoreUploads(files: files)
        try await queue.restoreUploads(files: files)
        let job = try #require(queue.jobs.first as? RemoteUploadJob)
        #expect(queue.jobs.count == 1 && job.canResume && !job.canPause)
        #expect(connections.withLock { $0 } == 0)
        try Data("changed".utf8).write(to: source, options: .atomic)
        job.resume()
        await job.finished()
        #expect(job.state == .failed && job.canRetry)
        #expect(connections.withLock { $0 } == 0)
        #expect(try Data(contentsOf: source) == Data("changed".utf8))
        queue.clearFinished()
        #expect(queue.jobs.count == 1)
        job.cancel()
        await job.finished()
        #expect(job.state == .cancelled && connections.withLock { $0 } == 0)
        #expect(try await original.pending().isEmpty)
        let staleJournal = original.journal(for: ticket)
        #expect(throws: CancellationError.self) { _ = try staleJournal.lease(for: ["stale worker"]) }
    }

    enum SavedDestination: CaseIterable { case legacy, legacyChanged, traversal, otherFile, otherFolder }

    @Test(arguments: SavedDestination.allCases)
    func anOlderTicketCanOnlyResumeAtItsOriginalURL(_ destination: SavedDestination) async throws {
        let env = try IndependentEnvironment(), tree = try TestTree("backup")
        let source = tree.url("backup"), backend = RecordingBackend()
        let handle = try FileHandle(forWritingTo: source)
        try handle.truncate(atOffset: UInt64(S3Client.multipartThreshold))
        try handle.close()
        let server = RemoteServer(id: UUID().uuidString, kind: .s3, name: "test", host: "storage.example", bucket: "bucket",
                                  region: "auto", accessKeyID: "test12345")
        let copies = RemoteCopyStore(root: tree.url("copies")) { $0 == server.id ? server : nil }
        let top = copies.top(of: server.id), folder = top.appending(path: "Cafe\u{301}")
        let tickets = UploadTickets(storage: env.storage)
        let ticket = try #require(try await tickets.create(source: source, folder: folder, server: server,
                                                          destination: "/Cafe\u{301}/backup", mayReplace: true))
        let ticketURL = UploadJournal.ticketURL(ticket.id, in: env.storage)
        let original = try #require(env.storage.read(ticketURL))
        var saved = try #require(try JSONSerialization.jsonObject(with: original) as? [String: Any])
        switch destination {
        case .legacy, .legacyChanged: saved["destination"] = nil
        case .traversal: saved["destination"] = "/../backup"
        case .otherFile: saved["destination"] = "/Café/backup.txt"
        case .otherFolder: saved["destination"] = "/other/backup"
        }
        let data = try JSONSerialization.data(withJSONObject: saved)
        try env.storage.write(data, to: ticketURL)
        if destination == .legacyChanged { copies.spellings.record(.init(visible: []), at: "/Café", under: top) }
        let queue = env.services.transfers
        try await queue.restoreUploads(files: RemoteFiles(copies: copies, backends: { _ in backend }))
        if destination == .otherFile || destination == .traversal {
            #expect(queue.jobs.isEmpty)
        } else {
            let job = try #require(queue.jobs.first as? RemoteUploadJob)
            job.resume()
            await job.finished()
            if destination == .legacy {
                #expect(job.state == .finished)
                #expect(backend.changes.map(FilePathKey.init) == [FilePathKey("upload /Cafe\u{301}/backup")])
                #expect(try await tickets.pending().isEmpty)
                return
            }
            #expect(job.state == .failed && job.canRetry)
        }
        #expect(backend.changes.isEmpty)
        #expect(env.storage.read(ticketURL) == data)
    }

    @Test func restoringUploadsKeepsTheirStagedFilesAndSkipsCleanupIfATicketIsUnreadable() async throws {
        let env = try IndependentEnvironment()
        let folders = env.services.copies.promisedDrops
        let saved = folders.root.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let expired = folders.root.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        for folder in [saved, expired] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("staged".utf8).write(to: folder.appending(path: "source"))
            try FileManager.default.setAttributes([.modificationDate: Date.distantPast], ofItemAtPath: folder.path)
        }
        let source = saved.appending(path: "source")
        let handle = try FileHandle(forWritingTo: source)
        try handle.truncate(atOffset: UInt64(S3Client.multipartThreshold))
        try handle.close()
        let server = RemoteServer(id: UUID().uuidString, kind: .s3, name: "test", host: "storage.example", bucket: "bucket",
                                  region: "auto", accessKeyID: "test12345")
        let tickets = UploadTickets(storage: env.storage)
        let ticket = try #require(try await tickets.create(source: source, folder: env.services.copies.remoteCopies.top(of: server.id),
                                                          server: server, destination: "/" + source.lastPathComponent, mayReplace: false))
        let damaged = UploadJournal.ticketURL(UUID(), in: env.storage)
        try Data("unreadable".utf8).write(to: damaged)
        let queue = env.services.transfers
        try await queue.restoreUploads(files: env.services.remote.files)
        #expect(queue.jobs.count == 1 && queue.jobs.first?.canResume == true)
        #expect(try String(contentsOf: expired.appending(path: "source"), encoding: .utf8) == "staged")
        try FileManager.default.removeItem(at: damaged)
        try await queue.restoreUploads(files: env.services.remote.files)
        #expect(!FileManager.default.fileExists(atPath: expired.path))
        try await tickets.validate(ticket)
        let job = try #require(queue.jobs.first as? RemoteUploadJob)
        job.cancel()
        await job.finished()
        #expect(job.state == .cancelled)
        try await queue.restoreUploads(files: env.services.remote.files)
        #expect(!FileManager.default.fileExists(atPath: saved.path))
    }
}
