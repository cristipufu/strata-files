import AppKit
import Synchronization
import Testing
@testable import Strata
@testable import StrataConnections
@testable import StrataFiles
@testable import StrataModel

/// Generates only the page requested out of a million distinct buckets.
private nonisolated final class MillionBuckets: ObjectAccountClient {
    let provider: RemoteServer.Kind
    private let requests = Mutex(0)
    private let stopped = StopFlag()
    init(_ provider: RemoteServer.Kind) { self.provider = provider }
    var count: Int { requests.withLock { $0 } }
    var isOpen: Bool { !stopped.isSet }
    func close() { stopped.set() }
    func openBucket(_ bucket: ObjectBucket) throws -> any ObjectBucketClient { throw RemoteError.unknownServer }
    func bucketPage(prefix: String, after token: String?) async throws -> ObjectBucketPage {
        requests.withLock { $0 += 1 }
        let digits = prefix.hasPrefix("bucket-") ? String(prefix.dropFirst(7)) : ""
        guard digits.count <= 6 else { throw S3Error.badResponse }
        let scale = String(repeating: "0", count: 6 - digits.count)
        guard let lower = Int(digits + scale), let upper = Int(digits + String(repeating: "9", count: scale.count)) else { throw S3Error.badResponse }
        let start = token.flatMap(Int.init) ?? lower
        let end = min(start + ObjectBucketPage.limit, upper + 1)
        guard (lower...upper).contains(start) else { throw S3Error.badResponse }
        let buckets = (start..<end).map { value in
            let digits = String(value)
            return ObjectBucket(name: "bucket-" + String(repeating: "0", count: 6 - digits.count) + digits)
        }
        return ObjectBucketPage(buckets: buckets, next: end <= upper ? String(end) : nil)
    }
}

struct ObjectAccountBrowserTests {
    @Test(arguments: [RemoteServer.Kind.googleStorage, .azure])
    func copyingAnObjectAddressIncludesItsLeadingMark(_ kind: RemoteServer.Kind) throws {
        let tree = try TestTree(), server = profile(kind, bucket: "bucket-one")
        let copies = RemoteCopyStore(root: tree.root) { _ in server }
        let file = copies.top(of: server.id).appending(path: "\u{301}chosen")
        #expect(copies.displayPath(file) == server.address + "/%CC%81chosen")
    }

    private func profile(_ kind: RemoteServer.Kind, bucket: String = "") -> RemoteServer {
        RemoteServer(id: UUID().uuidString, kind: kind, name: "Account",
                     host: kind == .googleStorage ? "storage.googleapis.com" : "storage.example", bucket: bucket,
                     region: "auto", accessKeyID: kind == .googleStorage ? "test@example.com" : "testaccount")
    }

    @Test(arguments: [RemoteServer.Kind.s3, .azure, .googleStorage])
    func millionBucketPanePagesSearchesAndCreatesOnlyTheOpenedCache(_ kind: RemoteServer.Kind) async throws {
        let client = MillionBuckets(kind), backend = ObjectAccountBackend(client: client)
        let server = profile(kind), environment = try IndependentEnvironment()
        let prefs = try Prefs.isolated()
        prefs.defaults.set(try JSONEncoder().encode([server]), forKey: "remoteServers")
        let credentials = RemoteKeychain(access: KeychainAccess(copy: { _ in (errSecSuccess, Data("fixture".utf8) as CFData) },
            add: { _ in errSecSuccess }, update: { _, _ in errSecSuccess }, delete: { _ in errSecSuccess }))
        let services = BrowserServices.isolated(preferences: prefs, storage: environment.storage, credentials: credentials,
                                               connector: RemoteConnector { _, _ in backend }, clipboard: environment.services.clipboard)
        let top = try services.remote.copies.prepare(server)
        let pane = BrowserViewController(services: services)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 300), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = pane
        window.setContentSize(NSSize(width: 360, height: 300))
        defer { window.close() }
        pane.load(top)
        let browser = try #require(pane.accountBrowser)
        await browser.request?.value
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(browser.table.numberOfRows == 1000 && client.count == 1)
        let visible = browser.table.rows(in: browser.table.visibleRect)
        #expect(visible.length > 0 && visible.length < 50, "Viewport: \(browser.table.visibleRect), pane: \(pane.view.bounds), account: \(browser.view.bounds)")
        #expect(browser.table.visibleRect.width >= 300)
        browser.nextPage()
        await browser.request?.value
        #expect(browser.page?.buckets.first?.name == "bucket-001000" && client.count == 2)
        browser.previousPage()
        await browser.request?.value
        #expect(browser.page?.buckets.first?.name == "bucket-000000" && client.count == 3)
        browser.search(prefix: "bucket-999")
        await browser.request?.value
        #expect(browser.page?.buckets.last?.name == "bucket-999999" && client.count == 4)
        #expect(browser.table.numberOfRows == 1000 && browser.page?.next == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: top.path).isEmpty)
        browser.table.selectRowIndexes(IndexSet(integer: 999), byExtendingSelection: false)
        browser.openSelection()
        await browser.request?.value
        #expect(try FileManager.default.contentsOfDirectory(atPath: top.path) == ["bucket-999999"])
        #expect(client.count == 4)
        pane.stopBackgroundWork()
        #expect(pane.accountBrowser == nil)
    }

    @Test func pageHistoryStaysBoundedAndRejectsRepeatedCursors() throws {
        var current = BucketPagePosition()
        for index in 1...10_000 { current = try current.advancing(to: String(index)) }
        #expect(current.previous.count == 64 && current.number == 10_001)
        #expect(throws: S3Error.badResponse) { _ = try current.advancing(to: "9999") }
        var previous = current.back()
        while let page = previous, !page.previous.isEmpty { previous = page.back() }
        #expect(previous?.number == current.number - 64)
    }

    @Test(arguments: [RemoteServer.Kind.s3, .azure, .googleStorage])
    func mixedScopeRelayRefusesToCopyIntoItsOwnSource(_ kind: RemoteServer.Kind) async throws {
        let tree = try TestTree(), account = profile(kind), named = profile(kind, bucket: "bucket-one")
        let copies = RemoteCopyStore(root: tree.root) { $0 == account.id ? account : $0 == named.id ? named : nil }
        let calls = Counter(), files = RemoteFiles(copies: copies, backends: { _ in calls.add(1); throw RemoteError.unknownServer })
        let source = copies.top(of: account.id).appending(path: "bucket-one/chosen")
        let top = copies.top(of: named.id)
        for destination in [top, top.appending(path: "chosen/subfolder"), top.appending(path: "chosen/\u{301}inside")] {
            await #expect(throws: POSIXError(.EINVAL)) {
                _ = try await files.relay(source, from: account, into: destination, expected: named, replacing: ["chosen"], stop: StopFlag(), progress: { _ in })
            }
        }
        #expect(!account.containsCopyDestination(source: "/bucket-one/chosen", destination: "/chosen-other/file", on: named))
        #expect(calls.value == 0)
    }
}

extension ObjectAccountBrowserTests {
    @Test func openingABucketRefusesAReplacedCacheDirectory() async throws {
        let server = profile(.azure), tree = try TestTree("elsewhere/bucket-000001/original")
        let copies = RemoteCopyStore(root: tree.url("cache")) { $0 == server.id ? server : nil }
        let top = try copies.prepare(server), bucket = top.appending(path: "bucket-000001")
        try FileManager.default.createSymbolicLink(at: bucket, withDestinationURL: tree.url("elsewhere/bucket-000001"))
        let originalLink = try FileManager.default.destinationOfSymbolicLink(atPath: bucket.path)
        let backend = ObjectAccountBackend(client: MillionBuckets(.azure))
        let files = RemoteFiles(copies: copies, backends: { _ in backend })
        await #expect(throws: (any Error).self) { _ = try await files.openBucket("bucket-000001", on: server) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: tree.url("elsewhere/bucket-000001").path) == ["original"])
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: bucket.path) == originalLink)
    }

    @Test func cancelledPageCannotReplaceSearchOrKeepTheClosedBrowserAlive() async throws {
        let started = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        var browser: ObjectAccountBrowser? = ObjectAccountBrowser(read: { prefix, _ in
            if prefix.isEmpty {
                started.continuation.yield()
                // Complete even if the request was cancelled, like a late provider callback.
                let delayed = Task { for await _ in release.stream { break } }
                await delayed.value
            }
            return ObjectBucketPage(buckets: [ObjectBucket(name: prefix.isEmpty ? "stale" : prefix)], next: nil)
        }, open: { _ in throw RemoteError.unknownServer }, navigate: { _ in })
        _ = browser?.view
        browser?.reload()
        var ready = started.stream.makeAsyncIterator()
        _ = await ready.next()
        let stale = browser?.request
        browser?.search(prefix: "current")
        await browser?.request?.value
        release.continuation.finish()
        await stale?.value
        #expect(browser?.page?.buckets.map(\.name) == ["current"])
        weak let owner = browser
        browser?.cancel()
        browser = nil
        #expect(owner == nil)
        started.continuation.finish()
    }
}

extension ObjectAccountBrowserTests {
    @Test func aPageFromAnotherSessionCannotOpenABucketAndTurningThePagePreservesOtherPanes() async throws {
        let client = MillionBuckets(.s3), account = ObjectAccountBackend(client: client)
        let first = try await account.page(prefix: "", after: nil)
        let original = try #require(first.buckets.first)
        _ = try await account.page(prefix: "bucket-999", after: nil)
        try await account.visit(original)
        #expect(try await account.kind(of: "/" + original.name) == .folder)
        #expect(client.count == 2)
        let other = ObjectAccountBackend(client: MillionBuckets(.s3))
        await #expect(throws: CancellationError.self) { try await other.visit(original) }
        account.close()
        await #expect(throws: CancellationError.self) { try await account.visit(original) }
    }
}

extension ObjectAccountBrowserTests {
    @Test func aMillionBucketWalkKeepsOnePageAndFinishesAtTheLastCursor() async throws {
        let client = MillionBuckets(.s3), account = ObjectAccountBackend(client: client)
        var token: String?, total = 0, last = ""
        repeat {
            let page = try await account.page(prefix: "", after: token)
            try #require(page.buckets.count == ObjectBucketPage.limit)
            total += page.buckets.count
            last = page.buckets.last?.name ?? ""
            token = page.next
        } while token != nil
        #expect(total == 1_000_000 && last == "bucket-999999" && client.count == 1000)
        // Reopening an item off-page makes one exact prefix lookup.
        #expect(try await account.kind(of: "/bucket-000005") == .folder)
        #expect(client.count == 1001)
    }
}
