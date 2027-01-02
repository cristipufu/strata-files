import CryptoKit
import Foundation
import Testing
@testable import StrataIndex
import StrataModel

struct IndexNameCacheTests {
    private func append(_ name: String, to parent: Int32, in store: inout IndexStore.Storage,
                        size: Int64? = nil) throws -> Int32 {
        let bytes = Array(name.utf8)
        let item = ScannedItem(nameOffset: 0, nameLength: bytes.count, isDirectory: size == nil,
                               isPackage: false, isSymlink: false, isHidden: false, isMountPoint: false,
                               size: size ?? 0, mtime: 1, allocatedSize: size)
        let ids = bytes.withUnsafeBytes { store.appendChildren([item], nameBuffer: $0, of: parent) }
        let id = try #require(ids.first)
        if size == nil { _ = store.finishedAllocationRead(of: id) }
        store.integrateNew(from: id)
        return id
    }

    private func fixture(_ detail: IndexFileDetail) throws -> IndexStore {
        let store = IndexStore(fileDetail: detail)
        try store.write { storage in
            let root = storage.addRoot(path: "/work", mtime: 0)
            let a = try append("a", to: root, in: &storage)
            let b = try append("b", to: root, in: &storage)
            _ = try append("report.txt", to: a, in: &storage, size: 12)
            _ = try append("report.txt", to: b, in: &storage, size: 31)
        }
        return store
    }

    @Test func onlyTheNameBytesAreSharedAcrossRowsAndRemovingTheFirstOwnerDoesNotLoseTheOther() throws {
        let tree = try TestTree("state/")
        let storage = SecureStorage.Context(directory: tree.url("state"), caches: tree.url("cache"),
                                            key: SymmetricKey(size: .bits256))
        let file = storage.url(IndexPersistence.cacheName)
        let full = try fixture(.allFiles)
        let shared = try fixture(.searchableFiles)
        #expect(full.read { $0.names.count } - shared.read { $0.names.count } == "report.txt".utf8.count)
        try IndexPersistence.save(shared, eventID: 1, excluded: [], to: file, storage: storage)
        let loaded = try IndexPersistence.load(from: file, storage: storage).0
        try loaded.write { store in
            let first = store.lookup("/work/a/report.txt")
            let second = store.lookup("/work/b/report.txt")
            let a = try #require(first)
            let b = try #require(second)
            #expect(a != b && store.nameStart[Int(a)] == store.nameStart[Int(b)])
            #expect(store.sizes[Int(a)].bytes == 12 && store.sizes[Int(b)].bytes == 31)
            store.nameByteLimit = store.names.count + "report.txt".utf8.count
            let fits = store.canAppend(entries: 1, nameBytes: 1)
            #expect(!fits)
            store.remove(a)
        }
        try IndexPersistence.save(loaded, eventID: 2, excluded: [], to: file, storage: storage)
        let reopened = try IndexPersistence.load(from: file, storage: storage).0
        let compacted = reopened.read { $0.compacted() }
        try IndexPersistence.save(compacted, eventID: 3, excluded: [], to: file, storage: storage)
        let saved = try IndexPersistence.load(from: file, storage: storage).0
        for index in [reopened, compacted, saved] {
            let hits = IndexSearch.run(.parse("report"), in: index, limit: 5)
            #expect(hits.hits.map(\.path) == ["/work/b/report.txt"])
            #expect(index.read { $0.sizes[0].bytes == 31 && $0.sizes[0].files == 1 })
        }
    }

    @Test func importingFlatNamesAcrossSeveralBlocksPreservesEveryByte() throws {
        let tree = try TestTree("state/")
        let storage = SecureStorage.Context(directory: tree.url("state"), caches: tree.url("cache"),
                                            key: SymmetricKey(size: .bits256))
        let file = storage.url(IndexPersistence.cacheName)
        let full = try fixture(.allFiles)
        let block = IndexBlockLayout.byteCapacity
        let names = [block - 40, block + 3, Int(UInt16.max), 9].enumerated().map { index, length in
            String(decoding: (0..<length).map { UInt8(65 + ($0 + index) % 26) }, as: UTF8.self)
        }
        try full.write { store in
            for name in names { _ = try append(name, to: 0, in: &store, size: 7) }
        }
        try IndexPersistence.save(full, eventID: 1, excluded: [], to: file, storage: storage)
        let (imported, _) = try IndexPersistence.loadForStartup(from: file, storage: storage,
                                                                importingPreviousIndex: false, fileDetail: .searchableFiles)
        let paths = imported.read { store in (0..<store.count).map { store.path(of: Int32($0)) } }
        #expect(paths == ["/work", "/work/a", "/work/b", "/work/a/report.txt", "/work/b/report.txt"]
            + names.map { "/work/" + $0 })
        #expect(imported.read { $0.names.count } == full.read { $0.names.count } - "report.txt".utf8.count)
    }

    @Test(arguments: [true, false])
    func conversionValidatesOriginalRangesBeforeSharingTheNames(repeatOffset: Bool) throws {
        let tree = try TestTree("state/")
        let storage = SecureStorage.Context(directory: tree.url("state"), caches: tree.url("cache"),
                                            key: SymmetricKey(size: .bits256))
        let file = storage.url(IndexPersistence.cacheName)
        let full = try fixture(.allFiles)
        full.write { store in
            if repeatOffset { store.nameStart[4] = store.nameStart[3] }
            else { store.nameLength[4] -= 1 }
        }
        try IndexPersistence.save(full, eventID: 1, excluded: [], to: file, storage: storage)
        #expect(throws: (any Error).self) {
            try IndexPersistence.loadForStartup(from: file, storage: storage, importingPreviousIndex: false,
                                                fileDetail: .searchableFiles)
        }
    }

    @Test func previousRangesMustMatchBothBoundariesOfOneLiteral() {
        var layout = IndexNameLayout(.searchableFiles, available: 16)
        func accepts(_ start: UInt32, length: UInt16) -> Bool {
            layout.accepts(offset: start, length: length)
        }
        #expect(accepts(0, length: 10))
        #expect(accepts(10, length: 6))
        #expect(!accepts(0, length: 16))
        #expect(!accepts(10, length: 5))
        #expect(!accepts(1, length: 9))
        #expect(!accepts(12, length: 6))
        #expect(accepts(0, length: 10))
        #expect(accepts(10, length: 6))
        #expect(layout.byteCount == 16 && layout.reusedBytes == 16)
        layout = IndexNameLayout(.allFiles, available: 16)
        #expect(accepts(0, length: 10))
        #expect(!accepts(0, length: 10))
    }

    @Test func onlyCompleteLiteralsCanBeSharedAcrossWordBoundaries() {
        let stops = [0, 1, 21, 63, 64, 65, 127, 129, 199, 384, 512]
        var layout = IndexNameLayout(.searchableFiles, available: 512)
        for (start, end) in zip(stops, stops.dropFirst()) {
            let accepted = layout.accepts(offset: UInt32(start), length: UInt16(end - start))
            #expect(accepted)
        }
        let ranges = Set(zip(stops, stops.dropFirst()).map { $0..<$1 })
        for start in 0..<512 {
            for end in (start + 1)...513 {
                let actual = layout.accepts(offset: UInt32(start), length: UInt16(end - start))
                if actual != ranges.contains(start..<end) {
                    Issue.record("Wrong literal boundaries at \(start)..<\(end)")
                    return
                }
            }
        }
        #expect(layout.reusedBytes == 512)
    }

    @Test func exactBytesSurviveCollisionsGrowthAndDifferentUnicodeSpellings() {
        var cache = IndexNameCache()
        var bytes = IndexColumn<UInt8>()
        let variants = ["A", "a", "Café", "Cafe\u{301}", "data", "data.txt"]
        let names = variants + (0..<80_000).map { "unit-\($0)" } + variants
        var valid = true
        for name in names {
            let utf8 = Array(name.utf8)
            let offset = Int(utf8.withUnsafeBytes { cache.append($0, to: &bytes, sharing: true) })
            if !bytes[offset..<(offset + utf8.count)].elementsEqual(utf8) { valid = false; break }
        }
        #expect(valid)
    }
}
