import CryptoKit
import Foundation
import Testing
@testable import StrataIndex
import StrataModel

struct IndexSizesTests {
    @Test func rankIncludesEarlierWordsAndExcludesTheRowItselfAtEveryBoundary() {
        var ranks = IndexRanks()
        let members = Set([0, 1, 62, 63, 64, 128, 191, 320, 321])
        for i in 0..<384 { ranks.append(members.contains(i)) }
        #expect(ranks.count == 384 && ranks.memberCount == members.count)
        for i in 0..<384 {
            let position = ranks.position(i)
            #expect(position.member == members.contains(i))
            #expect(ranks.contains(i) == position.member)
            #expect(position.before == members.count(where: { $0 < i }))
        }
    }

    private func append(_ range: Range<Int>, to storage: inout IndexStore.Storage) {
        var items: [ScannedItem] = []
        var names: [UInt8] = []
        for number in range {
            let name = Array("item-\(number).bin".utf8)
            let folder = number.isMultiple(of: 3)
            items.append(ScannedItem(nameOffset: names.count, nameLength: name.count, isDirectory: folder,
                                     isPackage: false, isSymlink: false, isHidden: false, isMountPoint: false,
                                     size: Int64(number) << 32, mtime: UInt32(number), allocatedSize: Int64(number) * 4096))
            names.append(contentsOf: name)
        }
        let ids = names.withUnsafeBytes { storage.appendChildren(items, nameBuffer: $0, of: 0) }
        #expect(ids.count == range.count)
        for id in ids where storage.isDirectory(id) { _ = storage.finishedAllocationRead(of: id) }
        storage.integrateNew(from: ids.lowerBound)
    }

    private func verify(_ store: IndexStore, numbers: [Int]) throws {
        let files = numbers.filter { !$0.isMultiple(of: 3) }
        let total = Int64(files.reduce(0, +))
        try store.read { storage in
            #expect(storage.sizes.totals.files.count == numbers.count - files.count + 1)
            #expect(storage.sizes.files.bytes.count == files.count)
            #expect(storage.sizes.files.allocated.count == files.count)
            #expect(storage.sizes[0].bytes == total << 32)
            #expect(storage.sizes[0].allocated == total * 4096)
            #expect(storage.sizes[0].files == files.count)
            for number in numbers {
                let found = storage.lookup("/work/item-\(number).bin")
                let id = try #require(found)
                let value = storage.sizes[Int(id)]
                if number.isMultiple(of: 3) {
                    #expect(storage.isDirectory(id) && value.files == 0 && value.bytes == 0 && value.allocated == 0)
                } else {
                    #expect(!storage.isDirectory(id) && value.files == 1)
                    #expect(value.bytes == Int64(number) << 32 && value.allocated == Int64(number) * 4096)
                }
            }
        }
        let hits = IndexSearch.run(.parse("ext:bin size:>1gb"), in: store, limit: 500)
        #expect(hits.total == files.count)
        #expect(Set(hits.hits.map(\.size)) == Set(files.map { Int64($0) << 32 }))
    }

    @Test func interleavedDirectoriesAndFilesKeepTheirOwnValuesAcrossBoundariesCheckpointsAndCompaction() throws {
        let tree = try TestTree("state/")
        let storage = SecureStorage.Context(directory: tree.url("state"), caches: tree.url("cache"),
                                            key: SymmetricKey(size: .bits256))
        let file = tree.url("state/index.sealed")
        let initial = IndexStore(fileDetail: .searchableFiles)
        initial.write {
            _ = $0.addRoot(path: "/work", mtime: 1)
            append(1..<64, to: &$0)
        }
        try verify(initial, numbers: Array(1..<64))
        try IndexPersistence.save(initial, eventID: 1, excluded: [], to: file, storage: storage)
        let reopened = try IndexPersistence.load(from: file, storage: storage).0
        reopened.write { append(64..<194, to: &$0) }
        try IndexPersistence.save(reopened, eventID: 2, excluded: [], to: file, storage: storage)
        let (updated, header) = try IndexPersistence.load(from: file, storage: storage)
        #expect(header.eventID == 2)
        try verify(updated, numbers: Array(1..<194))
        let retired: Set<Int> = [2, 63, 64, 65, 127, 128, 192]
        let compact = updated.write { columns in
            columns.removeChildren(retired.map { Int32($0) }, of: 0)
            return columns.compacted()
        }
        let kept = (1..<194).filter { !retired.contains($0) }
        try verify(compact, numbers: kept)
        try IndexPersistence.save(compact, eventID: 3, excluded: [], to: file, storage: storage)
        try verify(IndexPersistence.load(from: file, storage: storage).0, numbers: kept)
        try verify(initial, numbers: Array(1..<64))
    }

    @Test func shrinkingAndRegrowingLargeFilesReusesTheirOwnSlotsUntilCompaction() throws {
        let tree = try TestTree("state/")
        let storage = SecureStorage.Context(directory: tree.url("state"), caches: tree.url("cache"),
                                            key: SymmetricKey(size: .bits256))
        let file = storage.url(IndexPersistence.cacheName)
        var store = IndexStore(fileDetail: .searchableFiles)
        store.write { columns in
            _ = columns.addRoot(path: "/work", mtime: 1)
            let item = ScannedItem(nameOffset: 0, nameLength: 1, isDirectory: false, isPackage: false,
                                   isSymlink: false, isHidden: false, isMountPoint: false, size: 0, mtime: 0, allocatedSize: 0)
            [UInt8(ascii: "a")].withUnsafeBytes { bytes in
                _ = columns.appendChildren([item], nameBuffer: bytes, of: 0)
            }
            _ = columns.finishedAllocationRead(of: 0)
            columns.aggregate()
        }
        #expect(store.read { $0.sizes[0].files } == 1)
        try IndexPersistence.save(store, eventID: 0, excluded: [], to: file, storage: storage)
        let limit = Int64(Int32.max)
        let values = [limit, limit + 1, 23, Int64.max, 31]
        for (index, size) in values.enumerated() {
            let allocation = size / 2
            store.write { columns in
                var bytes: Int64 = 0, allocated: Int64 = 0, changed = false
                columns.updateFile(1, size: size, allocatedSize: allocation, mtime: UInt32(index + 1),
                                   bytesDelta: &bytes, allocatedDelta: &allocated, unknownChanged: &changed)
                columns.propagateTotals(from: 0, bytes: bytes, files: 0, allocatedBytes: allocated)
            }
            let event = UInt64(index + 1)
            try IndexPersistence.save(store, eventID: event, excluded: [], to: file, storage: storage)
            if size == Int64.max { try IndexPersistence.foldPendingChanges(in: file, storage: storage) }
            let (reopened, header) = try IndexPersistence.load(from: file, storage: storage)
            #expect(header.eventID == event)
            reopened.read { columns in
                let logicalSlots = index >= 1 ? 1 : 0
                let allocatedSlots = index >= 3 ? 1 : 0
                #expect(columns.sizes.files.bytes.wide.count == logicalSlots)
                #expect(columns.sizes.totals.bytes.wide.count == logicalSlots)
                #expect(columns.sizes.files.allocated.wide.count == allocatedSlots)
                #expect(columns.sizes.totals.allocated.wide.count == allocatedSlots)
                for id in 0...1 {
                    #expect(columns.sizes[id].bytes == size)
                    #expect(columns.sizes[id].allocated == allocation)
                    #expect(columns.sizes[id].files == 1)
                }
            }
            #expect(IndexSearch.run(.parse("a"), in: reopened, limit: 1).hits.first?.size == size)
            store = reopened
        }
        let compacted = store.read { $0.compacted() }
        compacted.read { columns in
            #expect(columns.sizes.files.bytes.wide.isEmpty && columns.sizes.totals.bytes.wide.isEmpty)
            #expect(columns.sizes.files.allocated.wide.isEmpty && columns.sizes.totals.allocated.wide.isEmpty)
            #expect(columns.sizes[0].bytes == 31 && columns.sizes[0].allocated == 15)
            #expect(columns.sizes[0].files == 1)
        }
    }

    @Test func invalidReferencesAreRejectedBeforeLoadingAnyLargeValues() throws {
        let invalid: [IndexColumn<Int32>] = [[-1, -1, -3], [-2, 1], [.min], [-1, -4]]
        var attempted = false
        for words in invalid {
            let column = IndexByteColumn(words: words, checkCancellation: {}) { count in
                attempted = true
                return count <= 3 ? IndexColumn(ContiguousArray(repeating: 5, count: count)) : []
            }
            #expect(column == nil)
        }
        #expect(!attempted)
        let short = IndexByteColumn(words: [-1, -2], checkCancellation: {}) { _ in [4] }
        #expect(short == nil)
        let valid = IndexByteColumn(words: [-2, .max, -1], checkCancellation: {}) { _ in [.max, 5] }
        let column = try #require(valid)
        #expect(column[0] == 5 && column[1] == Int32.max && column[2] == Int64.max)
        #expect(throws: CancellationError.self) {
            _ = try IndexByteColumn(words: [-1], checkCancellation: { throw CancellationError() }) { _ in [4] }
        }
    }

    @Test func aWrongFolderCountIsRejectedBeforeLookingUpAnEntry() throws {
        let tree = try TestTree("state/")
        let storage = SecureStorage.Context(directory: tree.url("state"), caches: tree.url("cache"),
                                            key: SymmetricKey(size: .bits256))
        let file = tree.url("state/index.sealed")
        let index = IndexStore(fileDetail: .searchableFiles)
        index.write {
            _ = $0.addRoot(path: "/work", mtime: 1)
            append(1..<66, to: &$0)
            $0.flags[64] |= IndexStore.Flag.directory
        }
        try IndexPersistence.save(index, eventID: 1, excluded: [], to: file, storage: storage)
        let before = try Data(contentsOf: file)
        #expect(throws: (any Error).self) { try IndexPersistence.load(from: file, storage: storage) }
        #expect(try Data(contentsOf: file) == before)
    }
}
