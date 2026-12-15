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
        let ticket = try #require(try await original.create(source: source, folder: folder, server: server, mayReplace: false))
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
                                                          server: server, mayReplace: false))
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
