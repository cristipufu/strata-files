import Foundation
import Testing
@testable import Strata
@testable import StrataAI
@testable import StrataConnections
@testable import StrataDev
@testable import StrataFiles
@testable import StrataQueue
@testable import StrataModel
@testable import StrataSearch

struct SemanticMemoryTests {
    private func configuration(_ directory: URL, sentences: Bool = false) -> SemanticIndex.Configuration {
        var config = SemanticIndex.Configuration(roots: [directory.deletingLastPathComponent()], storage: .shared)
        config.storeDirectory = directory
        config.sentenceEmbeddings = sentences
        config.throttle = .zero
        return config
    }

    @Test func aLimitedSearchKeepsTheSameWinnersAndPassagesAsAFullStableSort() throws {
        let root = URL(filePath: "/documents", directoryHint: .isDirectory)
        let policy = ContentIndexScope(roots: [root]).current
        let stamp = FileStamp(size: 100, modified: 0)
        let other = IndexedFile.Pending.Chunk(text: "other", start: 0, pages: [], terms: [], counts: [],
                                              length: 60, word: nil, sentence: nil)
        var corpus = SemanticCorpus(sentences: false)
        for number in 0..<211 {
            let count = UInt8(1 + (number * 13) % 31)
            let match = IndexedFile.Pending.Chunk(text: "quartz", start: 1, pages: [], terms: [Terms.hash("quartz")],
                                                 counts: [count], length: 60, word: nil, sentence: nil)
            let chunks = number.isMultiple(of: 2) ? [other, match] : [match, other]
            corpus.store(.init(stamp: stamp, title: nil, chunks: chunks), at: "/documents/note-\(number).txt")
        }
        let ranking = try #require(SemanticRanking(terms: ["quartz"], embedding: PassageEmbedding(), corpus: corpus,
                                                  folder: nil, policy: policy))
        let sorted = ranking.candidates.sorted { $0.keyword > $1.keyword }
        try #require(sorted.count == 211)
        for limit in [0, 1, 15, 100, Int.max] {
            let result = try #require(ranking.select(in: corpus, limit: limit, minimumScore: 0))
            let expected = sorted.prefix(limit)
            #expect(result.winners.map(\.candidate.path) == expected.map(\.path))
            #expect(result.winners.map(\.score) == expected.map { 0.4 * $0.keyword.squareRoot() })
            #expect(result.winners.allSatisfy {
                corpus.passage(at: $0.candidate.path, position: $0.position)?.text == "quartz"
            })
        }
    }

    private func basis(_ dimension: Int, _ first: Float) -> [Float] {
        [first] + Array(repeating: 0, count: dimension - 1)
    }

    private func record(_ first: Float?) -> IndexedFile.Pending {
        let word = first.map { Half.encode(basis(Embedder.wordDimension, $0)) }
        let sentence = first.map { Half.encode(basis(Embedder.sentenceDimension, -$0)) }
        let passage = IndexedFile.Pending.Chunk(text: "row", start: 0, pages: [], terms: [], counts: [],
                                                length: 1, word: word, sentence: sentence)
        return IndexedFile.Pending(stamp: FileStamp(size: 3, modified: 1), title: nil, chunks: [passage])
    }

    @Test func passagesWithoutAnEmbeddingReserveNoVectorBlocksAndCanBeReplaced() throws {
        var corpus = SemanticCorpus(sentences: true)
        let empty = record(nil)
        for id in 0...1024 { corpus.store(empty, at: "/\(id)") }
        #expect(corpus.vectorStorageBytes == (0, 0))
        #expect(try #require(corpus.document(at: "/790")?.chunks.first).word.isEmpty)
        let query = PassageEmbedding(word: basis(Embedder.wordDimension, 1), sentence: basis(Embedder.sentenceDimension, 1))
        var expected = [Float](repeating: 0, count: 1025)
        #expect(corpus.similarities(to: query).word == expected)
        corpus.store(record(1), at: "/12")
        corpus.store(record(-1), at: "/1024")
        expected[12] = 1
        expected[1024] = -1
        let actual = corpus.similarities(to: query)
        #expect(actual.word == expected)
        #expect(actual.sentence == expected.map { -$0 })
        #expect(try #require(corpus.document(at: "/511")?.chunks.first).sentence.isEmpty)
        #expect(try #require(corpus.document(at: "/512")?.chunks.first).word.isEmpty)
        let kept = try #require(corpus.retaining(["/511", "/512"]))
        #expect(kept.vectorStorageBytes == (0, 0))
    }

    @Test func scoringAndRecyclingPreserveRowsAcrossVectorBlocks() throws {
        let query = PassageEmbedding(word: basis(Embedder.wordDimension, 1), sentence: basis(Embedder.sentenceDimension, 1))
        var corpus = SemanticCorpus(sentences: true)
        let positive = record(1)
        for id in 0...1024 { corpus.store(positive, at: "/\(id)") }
        let checkpoint = corpus
        corpus.remove("/511")
        corpus.store(record(nil), at: "/new")
        corpus.store(record(-1), at: "/512")
        corpus.remove("/1024")

        var expected = [Float](repeating: 1, count: 1025)
        expected[511] = 0
        expected[512] = -1
        expected[1024] = 0
        let actual = corpus.similarities(to: query)
        #expect(actual.word == expected)
        #expect(actual.sentence == expected.map { -$0 })
        let scoped = corpus.similarities(to: query, for: corpus.files.filter { $0.key == "/512" })
        try #require(scoped.word.count == expected.count && scoped.sentence.count == expected.count)
        #expect(scoped.word[512] == -1 && scoped.sentence[512] == 1)
        #expect(scoped.word.prefix(512).allSatisfy { $0 == 0 })
        #expect(scoped.sentence.prefix(512).allSatisfy { $0 == 0 })
        #expect(checkpoint.similarities(to: query).word.allSatisfy { $0 == 1 })
        #expect(try #require(corpus.document(at: "/new")?.chunks.first).word.isEmpty)
        let kept = try #require(corpus.retaining(["/512"]))
        #expect(kept.files["/512"]?.revision == corpus.files["/512"]?.revision)
        #expect(kept.similarities(to: query).word == [-1])
        #expect(kept.similarities(to: query).sentence == [1])
        #expect(kept.document(at: "/512")?.chunks.first?.text == "row")
    }

    @Test func disabledSentenceEmbeddingsUseNoStorageAndKeepSearchResults() async throws {
        let tree = try TestTree("store/")
        try SemanticFixture.write(SemanticFixture.make(passages: 100, sentences: false, root: tree.root), to: tree.url("store"))
        let index = SemanticIndex(configuration: configuration(tree.url("store")))
        let hits = await index.search("stratamemoryprobe", limit: 1)
        #expect(hits.first?.url.lastPathComponent == "document-50.txt")
        #expect(hits.first?.snippet.contains("stratamemoryprobe") == true)
        #expect(await index.indexedFileCount == 100)
        let bytes = await index.vectorStorageBytes
        #expect(bytes.word >= 100 * Embedder.wordDimension * 2)
        #expect(bytes.sentence == 0)
        #expect(tree.snapshot() == ["store/", "store/index.sealed"])
    }

    @Test(arguments: [false, true])
    func loadingAndSavingKeepBothEmbeddingFormatsAndForgetOnlyTheChosenDocument(_ sentences: Bool) async throws {
        let tree = try TestTree("store/")
        let fixture = SemanticFixture.make(passages: 4, sentences: sentences, root: tree.root)
        try SemanticFixture.write(fixture, to: tree.url("store"))
        let index = SemanticIndex(configuration: configuration(tree.url("store"), sentences: sentences))
        _ = await index.search("")
        let bytes = await index.vectorStorageBytes
        #expect(bytes.sentence >= (sentences ? 4 * Embedder.sentenceDimension * 2 : 0))
        if !sentences { #expect(bytes.sentence == 0) }
        await index.forget(tree.url("document-0.txt"))
        await index.save()
        let stored = try SemanticFixture.read(from: tree.url("store"), sentences: sentences)
        #expect(stored.sentences == sentences)
        #expect(stored.files.count == 3)
        for file in stored.files {
            let original = try #require(fixture.files.first { $0.path == file.path })
            #expect(file.chunks.first?.word == original.chunks.first?.word)
            #expect(file.chunks.first?.sentence == original.chunks.first?.sentence)
            #expect(file.chunks.first?.text == original.chunks.first?.text)
            #expect(file.chunks.first?.terms == original.chunks.first?.terms)
        }
        let reopened = SemanticIndex(configuration: configuration(tree.url("store"), sentences: sentences))
        _ = await reopened.search("")
        #expect(await reopened.indexedFileCount == 3)
        #expect(tree.snapshot() == ["store/", "store/index-v4.sealed", "store/index.sealed"])
    }

    @Test func forgettingTheLastSearchableDocumentReleasesBothVectorBuffers() async throws {
        let tree = try TestTree("store/")
        var fixture = SemanticFixture.make(passages: 3, sentences: true, root: tree.root)
        fixture.files[2].chunks = []
        try SemanticFixture.write(fixture, to: tree.url("store"))
        let index = SemanticIndex(configuration: configuration(tree.url("store"), sentences: true))
        await index.forget(tree.url("document-0.txt"))
        let retained = await index.vectorStorageBytes
        #expect(retained.word > 0 && retained.sentence > 0)
        await index.forget(tree.url("document-1.txt"))
        let released = await index.vectorStorageBytes
        #expect(released.word == 0 && released.sentence == 0)
        #expect(await index.save())
        let saved = try SemanticFixture.read(from: tree.url("store"), sentences: true)
        #expect(saved.files.map(\.path) == [fixture.files[2].path])
    }

    @Test func recycledRowsAndResetKeepDisabledVectorsEmpty() async throws {
        let tree = try TestTree("store/", "new.txt")
        try SemanticFixture.write(SemanticFixture.make(passages: 4, sentences: false, root: tree.root), to: tree.url("store"))
        let index = SemanticIndex(configuration: configuration(tree.url("store")))
        _ = await index.search("")
        await index.forget(tree.url("document-1.txt"))
        try "stratamemoryprobe an updated searchable document".write(to: tree.url("new.txt"), atomically: true, encoding: .utf8)
        await index.refresh(tree.url("new.txt"))
        await index.save()
        #expect(await index.indexedFileCount == 4)
        #expect(await index.vectorStorageBytes.sentence == 0)
        let saved = try SemanticFixture.read(from: tree.url("store"))
        #expect(saved.files.contains { $0.path == tree.url("new.txt").standardizedFileURL.path })
        #expect(!saved.files.contains { $0.path == tree.url("document-1.txt").lexicallyStandardized.path })
        await index.reset()
        let cleared = await index.vectorStorageBytes
        #expect(cleared.word == 0 && cleared.sentence == 0)
        #expect(await index.indexedFileCount == 0)
        #expect(tree.snapshot() == ["new.txt", "store/"])
    }

    @Test(arguments: [false, true])
    func emptyAndMismatchedIndexesNeverAllocateOrReuseRows(_ sentences: Bool) async throws {
        let tree = try TestTree("store/")
        try SemanticFixture.write(SemanticFixture.make(passages: 0, sentences: sentences, root: tree.root), to: tree.url("store"))
        let empty = SemanticIndex(configuration: configuration(tree.url("store"), sentences: sentences))
        #expect(await empty.search("a searchable document").isEmpty)
        #expect(await empty.indexedFileCount == 0)
        let emptyBytes = await empty.vectorStorageBytes
        #expect(emptyBytes.word == 0 && emptyBytes.sentence == 0)
        try SemanticFixture.write(SemanticFixture.make(passages: 4, sentences: sentences, root: tree.root), to: tree.url("store"))
        let before = try Data(contentsOf: tree.url("store/index.sealed"))
        let mismatch = SemanticIndex(configuration: configuration(tree.url("store"), sentences: !sentences))
        #expect(await mismatch.search("a searchable document").isEmpty)
        #expect(await mismatch.indexedFileCount == 0)
        let mismatchBytes = await mismatch.vectorStorageBytes
        #expect(mismatchBytes.word == 0 && mismatchBytes.sentence == 0)
        await mismatch.save()
        #expect(try Data(contentsOf: tree.url("store/index.sealed")) == before)
        #expect(tree.snapshot() == ["store/", "store/index.sealed"])
    }
}
