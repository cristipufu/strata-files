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

struct IndexSearchSafetyTests {
    @Test func ordinaryTermsKeepTheSameRankingAsAFilterAcceptingEverySize() async throws {
        let tree = try TestTree(".state/", "p/Café.txt", "p/CAFE-REPORT.txt", "p/.cafe", "p/.cache/report.txt",
                                "p/source-0.swift", "p/SOURCE-00.swift", "p/pre-source-0.SWIFT", "p/Ÿreport")
        let fixture = try await IndexWorkerFixture.start(tree)
        for scope in [nil, tree.url("p").path] {
            for word in ["cafe", ".cafe", "report", "source-0.swift", "source-00", "s", "swift", "ÿ", "absent"] {
                var query = IndexQuery.parse(word)
                query.scopePath = scope
                let direct = IndexSearch.run(query, in: fixture.store, limit: 10)
                query.minSize = 0
                let filtered = IndexSearch.run(query, in: fixture.store, limit: 10)
                #expect(direct.total == filtered.total)
                #expect(direct.hits.map(\.path) == filtered.hits.map(\.path))
                #expect(direct.hits.map(\.score) == filtered.hits.map(\.score))
            }
        }
    }

    @Test(arguments: [1, 254, 255, 256, 300])
    func deepPathQueriesKeepMatchingWithoutOverflow(_ depth: Int) {
        let store = IndexStore()
        store.write { store in
            var parent = store.addRoot(path: "/synthetic", mtime: 0)
            for index in 0...depth {
                let name = Array((index == depth ? "target.txt" : "a").utf8)
                let item = ScannedItem(nameOffset: 0, nameLength: name.count, isDirectory: index < depth,
                                       isPackage: false, isSymlink: false, isHidden: false, isMountPoint: false,
                                       size: 0, mtime: 0)
                parent = name.withUnsafeBytes { store.appendChildren([item], nameBuffer: $0, of: parent).lowerBound }
            }
        }
        let path = String(repeating: "a/", count: depth)
        let result = IndexSearch.run(IndexQuery.parse(path + "target"), in: store, limit: 10)
        #expect(result.total == 1)
        #expect(result.hits.first?.path.hasSuffix("/target.txt") == true)
        #expect(IndexSearch.run(IndexQuery.parse(path + "a/target"), in: store, limit: 10).total == 0)
        #expect(IndexSearch.run(IndexQuery.parse("in:a target"), in: store, limit: 10).total == 1)
        let scoped = path + "target in:a a/target in:synthetic"
        #expect(IndexSearch.run(IndexQuery.parse(scoped), in: store, limit: 10).total == 1)
        #expect(IndexSearch.run(IndexQuery.parse(scoped + " in:missing"), in: store, limit: 10).total == 0)
    }
}
