import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import StrataAI
@testable import StrataModel

struct SemanticProgressTests {
    private func configuration(_ tree: TestTree) -> SemanticIndex.Configuration {
        let storage = SecureStorage.Context(directory: tree.url("state"), caches: tree.url("cache"),
                                            key: SymmetricKey(size: .bits256))
        var configuration = SemanticIndex.Configuration(roots: [tree.url("documents")], storage: storage)
        configuration.throttle = .zero
        return configuration
    }

    private func index(_ configuration: SemanticIndex.Configuration,
                       now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) -> SemanticIndex {
        let embedder = Embedder(label: "strata.tests.semantic-progress", qos: .utility, sentences: false) { _, _ in
            PassageEmbedding()
        }
        return SemanticIndex(configuration: configuration, indexEmbedder: embedder, queryEmbedder: embedder, now: now)
    }

    @Test func folderScopeIsAppliedBeforeTopFifteen() async throws {
        let paths = (0..<20).map { "documents/folder-\($0)/quartz.txt" }
        let tree = try TestTree(paths)
        let index = index(configuration(tree))
        try await index.update()
        let everywhere = await index.search("quartz", limit: 15)
        try #require(everywhere.count == 15)
        let missing = try #require(paths.map(tree.url).first { file in
            !everywhere.contains { $0.url.lexicallyStandardized == file.lexicallyStandardized }
        })
        let scoped = await index.search("quartz", in: missing.deletingLastPathComponent(), limit: 15)
        #expect(scoped.map { $0.url.lexicallyStandardized } == [missing.lexicallyStandardized])
    }

    @Test func refreshAndScanRespectTheSameBoundaries() async throws {
        let paths = ["documents/kept/quartz.txt", "documents/optout/quartz.txt", "documents/node_modules/quartz.txt",
                     "documents/repo/.git/", "documents/repo/quartz.txt", "documents/.hidden/quartz.txt",
                     "documents-old/quartz.txt", "documents/link -> documents-old"]
        let tree = try TestTree(paths)
        let roots = [tree.url("documents")]
        let exclusions = [tree.url("documents/optout").path]
        let index = index(configuration(tree))
        index.scope.configure(enabled: true, roots: roots, excluding: exclusions)
        for path in paths.filter({ $0.hasSuffix(".txt") }) + ["documents/link/quartz.txt"] {
            await index.refresh(tree.url(path))
        }
        #expect(await index.indexedFileCount == 1)
        try await index.update()
        #expect(await index.indexedFileCount == 1)
        let matches = await index.search("quartz").map { $0.url.lexicallyStandardized.path }
        #expect(matches == [tree.url(paths[0]).lexicallyStandardized.path])
        index.scope.configure(enabled: false, roots: roots, excluding: [])
        await index.refresh(tree.url(paths[1]))
        try await index.update()
        #expect(await index.indexedFileCount == 1)
        #expect(await index.search("quartz").isEmpty)
    }

    @Test func refreshAndScanSkipCachesAndRecognizeBuildOutputsOnlyInsideTheRoot() async throws {
        let searchable = ["documents/Caches-old", "documents/notes/out", "documents/notes/bin",
                          "documents/empty/obj", "explicit/bin"]
        let skipped = ["documents/Caches", "documents/site/out", "documents/site/coverage",
                       "documents/code/bin", "documents/code/obj", "documents/other/bin"]
        let markers = ["documents/site/package.json", "documents/code/App.csproj", "documents/other/App.fsproj",
                       "documents/empty/Example.csproj/", "explicit/App.csproj"]
        let documents = (searchable + skipped).map { $0 + "/quartz.txt" }
        let tree = try TestTree(documents + markers)
        var config = configuration(tree)
        config.roots.append(tree.url("explicit/bin"))
        let content = index(config)
        let expected = Set(searchable.map { tree.url($0 + "/quartz.txt").lexicallyStandardized.path })
        func matches(_ owner: SemanticIndex) async -> Set<String> {
            let hits = await owner.search("quartz", limit: documents.count)
            return Set(hits.filter { $0.url.lastPathComponent == "quartz.txt" }.map { $0.url.lexicallyStandardized.path })
        }

        for path in documents { await content.refresh(tree.url(path)) }
        #expect(await matches(content) == expected)
        try await content.update()
        #expect(await matches(content) == expected)
        #expect(await matches(index(config)) == expected)
    }

    @Test(.archiveWorkerApp) func anUnreadablePDFDoesNotStopOtherDocumentsOrTheNextIndexPass() async throws {
        let tree = try TestTree("documents/broken.pdf", "documents/valid.pdf", "documents/quartz.txt")
        let broken = tree.url("documents/broken.pdf")
        let valid = tree.url("documents/valid.pdf")
        let original = try PDFPreviewFixture.data(text: "Searchable quartz report")
        try original.write(to: valid)
        try original.prefix(32).write(to: broken)
        let config = configuration(tree)
        let first = index(config)
        try await first.update()
        #expect(await first.indexedFileCount == 2)
        let hits = await first.search("quartz")
        #expect(Set(hits.map { $0.url.lastPathComponent }) == ["valid.pdf", "quartz.txt"])
        #expect(hits.first { $0.url.lastPathComponent == "valid.pdf" }?.page == 1)

        let reopened = index(config)
        try original.write(to: broken)
        try await reopened.update()
        #expect(await reopened.indexedFileCount == 3)
        #expect(try Data(contentsOf: valid) == original && Data(contentsOf: broken) == original)
        #expect(tree.text("documents/quartz.txt") == "documents/quartz.txt")
    }

    @Test(arguments: [false, true])
    func checkpointsWaitForTheirIntervalAndCompletionAlwaysSaves(advance: Bool) async throws {
        let tree = try TestTree((0..<102).map { "documents/file-\($0).txt" })
        let configuration = configuration(tree)
        let clock = Mutex(ContinuousClock.now)
        let index = index(configuration, now: { clock.withLock { $0 } })
        let saved = configuration.storeDirectory.appending(path: "index-v4.sealed")
        let snapshots = Mutex<[Data?]>([])
        try await index.update { report in
            guard report.phase == .indexing else { return }
            if advance && report.processed == 0 { clock.withLock { $0 += .seconds(30) } }
            if report.processed == 1 || report.processed == 101 {
                let bytes = try? Data(contentsOf: saved)
                snapshots.withLock { $0.append(bytes) }
            }
        }
        let during = snapshots.withLock { $0 }
        try #require(during.count == 2)
        #expect((during[0] != nil) == advance)
        #expect(during[0] == during[1], "Document count must not trigger another full checkpoint before its interval")
        let reopened = self.index(configuration)
        _ = await reopened.search("")
        #expect(await reopened.indexedFileCount == 102)
        #expect(try Data(contentsOf: saved) != during[1])
    }

    @Test func aFailedSaveRetainsItsChangesForTheNextAttempt() async throws {
        let tree = try TestTree("documents/first.txt", "documents/second.txt")
        let configuration = configuration(tree)
        let index = index(configuration)
        await index.refresh(tree.url("documents/first.txt"))
        await index.save()
        let saved = configuration.storeDirectory.appending(path: "index-v4.sealed")
        let previous = try Data(contentsOf: saved)
        try FileManager.default.removeItem(at: saved)
        try FileManager.default.createDirectory(at: saved, withIntermediateDirectories: false)
        await index.refresh(tree.url("documents/second.txt"))
        await index.save()
        try FileManager.default.removeItem(at: saved)
        try previous.write(to: saved)
        await index.save()
        let reopened = self.index(configuration)
        _ = await reopened.search("")
        #expect(await reopened.indexedFileCount == 2)
        #expect(tree.text("documents/first.txt") == "documents/first.txt")
        #expect(tree.text("documents/second.txt") == "documents/second.txt")
    }

    @Test func cancellingAnUpdateSavesFinishedDocumentsBeforeTheCheckpointInterval() async throws {
        let tree = try TestTree("documents/first.txt", "documents/second.txt")
        let configuration = configuration(tree)
        let instant = ContinuousClock.now
        let index = index(configuration, now: { instant })
        let task = Task {
            try await index.update { report in
                if report.phase == .indexing && report.processed == 1 {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }
        }
        do {
            try await task.value
            Issue.record("The update should stop at the cancelled document")
        } catch is CancellationError {}
        let reopened = self.index(configuration)
        _ = await reopened.search("")
        #expect(await reopened.indexedFileCount == 1)
        #expect(tree.text("documents/first.txt") == "documents/first.txt")
        #expect(tree.text("documents/second.txt") == "documents/second.txt")
    }

    @Test func countsSurviveDuplicateRecordsReplacementEmptyContentAndReset() async throws {
        let tree = try TestTree("documents/document-0.txt")
        let configuration = configuration(tree)
        var fixture = SemanticFixture.make(passages: 4, sentences: false, root: tree.url("documents"))
        fixture.files[1].chunks = []
        fixture.files.append(fixture.files[0])
        try FileManager.default.createDirectory(at: configuration.storeDirectory, withIntermediateDirectories: true)
        let saved = configuration.storeDirectory.appending(path: "index.sealed")
        try configuration.storage.write(PropertyListEncoder().encode(fixture), to: saved)
        let index = index(configuration)
        _ = await index.search("")
        #expect(await index.indexedFileCount == 3)

        let document = tree.url("documents/document-0.txt")
        await index.refresh(document)
        #expect(await index.indexedFileCount == 3)
        try Data().write(to: document)
        await index.refresh(document)
        #expect(await index.indexedFileCount == 2)
        await index.forget(document)
        await index.forget(document)
        #expect(await index.indexedFileCount == 2)
        // A missing formerly indexed document is forgotten without counting an empty record.
        await index.refresh(tree.url("documents/document-2.txt"))
        #expect(await index.indexedFileCount == 1)
        await index.save()
        let reopened = self.index(configuration)
        _ = await reopened.search("")
        #expect(await reopened.indexedFileCount == 1)
        await reopened.reset()
        #expect(await reopened.indexedFileCount == 0)
        #expect(!FileManager.default.fileExists(atPath: saved.path))
        #expect(try Data(contentsOf: document).isEmpty)
    }

    @Test func progressCountsOnlySearchableDocumentsAcrossIncrementalPasses() async throws {
        let tree = try TestTree("documents/first.txt", "documents/second.txt", "documents/empty.txt")
        try Data().write(to: tree.url("documents/empty.txt"))
        let index = index(configuration(tree))
        let reports = Mutex<[SemanticIndexProgress]>([])
        try await index.update { report in reports.withLock { $0.append(report) } }
        #expect(await index.indexedFileCount == 2)
        #expect(reports.withLock { $0.last?.phase } == .done)
        #expect(reports.withLock { $0.last?.indexedFiles } == 2)
        #expect(reports.withLock { $0.allSatisfy { (0...2).contains($0.indexedFiles) } })

        reports.withLock { $0.removeAll() }
        try await index.update { report in reports.withLock { $0.append(report) } }
        #expect(reports.withLock { $0.map(\.phase) } == [.scanning, .done])
        #expect(reports.withLock { $0.allSatisfy { $0.indexedFiles == 2 } })
        try FileManager.default.removeItem(at: tree.url("documents/first.txt"))
        try await index.update()
        #expect(await index.indexedFileCount == 1)
    }

    @Test func datalessCloudFilesAreSkippedWithoutStampingAndIndexedOnceDownloadedWithUnchangedMetadata() async throws {
        let tree = try TestTree("documents/local.txt", "documents/cloud.txt", "documents/evicted-during-pass.txt",
                                "documents/package.rtfd/TXT.rtf", "documents/archived/inside.txt")
        let cloudURL = tree.url("documents/cloud.txt")
        let evictedURL = tree.url("documents/evicted-during-pass.txt")
        let packageMemberURL = tree.url("documents/package.rtfd/TXT.rtf")
        let archivedFolderURL = tree.url("documents/archived")
        try Data("{\\rtf1\\ansi bundled note}".utf8).write(to: packageMemberURL)
        let initialCloudAttrs = try FileManager.default.attributesOfItem(atPath: cloudURL.path)
        let datalessNames = Mutex<Set<String>>([
            cloudURL.lastPathComponent, packageMemberURL.lastPathComponent, archivedFolderURL.lastPathComponent,
        ])
        let embeddedCount = Mutex(0)

        var config = configuration(tree)
        config.minimumScore = 0
        config.isDataless = { url in datalessNames.withLock { $0.contains(url.lastPathComponent) } }
        let embedder = Embedder(label: "strata.tests.semantic-dataless", qos: .utility, sentences: false) { _, _ in
            embeddedCount.withLock { $0 += 1 }
            return PassageEmbedding()
        }
        let index = SemanticIndex(configuration: config, indexEmbedder: embedder, queryEmbedder: embedder)
        let firstPassTotal = Mutex<Int?>(nil)

        try await index.update { report in
            if report.phase == .indexing {
                firstPassTotal.withLock { if $0 == nil { $0 = report.total } }
                if report.current?.lastPathComponent == evictedURL.lastPathComponent {
                    datalessNames.withLock { _ = $0.insert(evictedURL.lastPathComponent) }
                }
            }
        }
        await index.refresh(cloudURL)
        #expect(firstPassTotal.withLock { $0 } == 2)
        #expect(await index.indexedFileCount == 1)
        #expect(embeddedCount.withLock { $0 } == 1)

        // Downloading a dataless file clears SF_DATALESS without changing its size or modification date.
        let afterSkipAttrs = try FileManager.default.attributesOfItem(atPath: cloudURL.path)
        #expect(afterSkipAttrs[.size] as? NSNumber == initialCloudAttrs[.size] as? NSNumber)
        #expect(afterSkipAttrs[.modificationDate] as? Date == initialCloudAttrs[.modificationDate] as? Date)

        datalessNames.withLock { $0.removeAll() }
        try await index.update()
        #expect(await index.indexedFileCount == 5)
        #expect(embeddedCount.withLock { $0 } == 5)

        // Offloading an already-indexed document or folder to the cloud keeps its indexed content searchable.
        datalessNames.withLock {
            $0 = [cloudURL.lastPathComponent, packageMemberURL.lastPathComponent, archivedFolderURL.lastPathComponent]
        }
        try await index.update()
        #expect(await index.indexedFileCount == 5)
        #expect(embeddedCount.withLock { $0 } == 5)
        #expect(await index.search("cloud").map(\.url.lastPathComponent) == ["cloud.txt"])
        #expect(await index.search("bundled").map(\.url.lastPathComponent) == ["package.rtfd"])
        #expect(await index.search("inside").map(\.url.lastPathComponent) == ["inside.txt"])

        // Deleting an offloaded document removes it from the index.
        try FileManager.default.removeItem(at: cloudURL)
        try await index.update()
        #expect(await index.indexedFileCount == 4)
        #expect(tree.text("documents/local.txt") == "documents/local.txt")
    }
}
