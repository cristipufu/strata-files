import Foundation
import Testing
@testable import StrataModel

/// Exercise the adapter's own cancellation and synchronous failure paths without invoking NetFS.
@MainActor struct ServerConnectionRequestTests {
    private func endpoint() throws -> URL {
        try ServerConnection.url(from: "nfs://fixture.invalid/export").get()
    }

    @Test func immediateCompletionReleasesTheNativeIDAndIgnoresDuplicateReplies() async throws {
        for status in [Int32(0), EEXIST, EACCES, ECANCELED] {
            let request = ServerConnection.Request()
            let folder = URL(filePath: "/Volumes/Owned", directoryHint: .isDirectory)
            var stops = 0
            let result = await request.run(try endpoint(), start: { _, reply in
                reply(status, folder.path)
                reply(0, "/Volumes/Another")
                return { stops += 1 }
            }, locate: { _ in
                Issue.record("A reply with a path needs no lookup")
                return nil
            })
            request.cancel()
            #expect(stops == 0)
            switch status {
            case 0, EEXIST: #expect(result == .success(folder))
            case ECANCELED: #expect(result == nil)
            default: #expect(result == ServerConnection.problem(status).map { .failure($0) })
            }
        }
    }

    @Test func cancellationReleasesExactlyOneNativeRequestIncludingAReentrantReply() async throws {
        let request = ServerConnection.Request()
        let endpoint = try endpoint()
        let (started, signal) = AsyncStream<Void>.makeStream()
        var stops = 0
        let work = Task {
            await request.run(endpoint, start: { _, reply in
                signal.yield()
                signal.finish()
                return {
                    stops += 1
                    reply(0, "/Volumes/Late")
                }
            }, locate: { _ in nil })
        }
        for await _ in started { break }
        request.cancel()
        request.cancel()
        #expect(await work.value == nil)
        #expect(stops == 1)
        let cancelled = ServerConnection.Request()
        cancelled.cancel()
        let result = await cancelled.run(endpoint, start: { _, _ in
            Issue.record("A cancelled request started a mount")
            return nil
        }, locate: { _ in nil })
        #expect(result == nil)
    }

    @Test func aMissingOrInvalidMountPointNeverOpensTheCurrentDirectoryOrStartupDisk() async throws {
        for path: String? in [nil, "", "relative", "/", "/tmp/..", "/Volumes/a\u{0}b"] {
            let request = ServerConnection.Request()
            let result = await request.run(try endpoint(), start: { _, reply in
                reply(0, path)
                return nil
            }, locate: { _ in nil })
            #expect(result == ServerConnection.problem(EIO).map { .failure($0) })
        }
    }

    @Test func alreadyMountedHandsCancellationToTheLookupAndNeverTouchesTheExpiredRequest() async throws {
        for cancel in [false, true] {
            let request = ServerConnection.Request(), lookup = ControlledServerMounts()
            let endpoint = try endpoint()
            let folder = URL(filePath: "/Volumes/Found", directoryHint: .isDirectory)
            var stops = 0
            let work = Task {
                await request.run(endpoint, start: { _, reply in
                    reply(EEXIST, nil)
                    return { stops += 1 }
                }, locate: { url in
                    try? await lookup.mount(url, request: request)?.get()
                })
            }
            await lookup.waitForStarts(1)
            if cancel { request.cancel() }
            await lookup.finish(0, .success(folder))
            #expect(await work.value == (cancel ? nil : .success(folder)))
            request.cancel()
            #expect(stops == 0)
            #expect(await lookup.addresses == [endpoint])
        }
    }
}
