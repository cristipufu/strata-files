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

struct IndexGrowthTests {
    private func append(_ range: Range<Int>, to store: IndexStore) {
        var names: [UInt8] = [], items: [ScannedItem] = []
        for number in range {
            let bytes = Array("file-\(number).txt".utf8)
            items.append(ScannedItem(nameOffset: names.count, nameLength: bytes.count, isDirectory: false, isPackage: false,
                                     isSymlink: number == 5, isHidden: number == 6, isMountPoint: false,
                                     size: Int64(number + 1), mtime: UInt32(number), fileKey: UInt32(number + 1)))
            names.append(contentsOf: bytes)
        }
        store.write { store in
            names.withUnsafeBytes { _ = store.appendChildren(items, nameBuffer: $0, of: 0,
                                                            folderKinds: Array(repeating: .ordinary, count: items.count)) }
        }
    }

    private func fixture(files: Int, detail: IndexFileDetail = .allFiles) -> IndexStore {
        let store = IndexStore(fileDetail: detail)
        store.write { store in
            store.reserve(entries: files + 1)
            _ = store.addRoot(path: "/synthetic", mtime: 0)
        }
        for base in stride(from: 0, to: files, by: 4096) { append(base..<min(base + 4096, files), to: store) }
        store.write { $0.aggregate() }
        return store
    }

    private func addresses(_ store: IndexStore) -> [UInt] {
        func address<T>(_ column: IndexColumn<T>) -> UInt {
            column.withUnsafeBufferPointer { UInt(bitPattern: $0.baseAddress) }
        }
        return store.read { store in
            return [address(store.parent), address(store.firstChild), address(store.nextSibling), address(store.nameStart),
                    address(store.nameLength), address(store.sizes.totals.files), address(store.mtime), address(store.fileKey),
                    address(store.flags), address(store.names)]
                + [store.sizes.totals.bytes, store.sizes.totals.allocated, store.sizes.files.bytes, store.sizes.files.allocated]
                    .flatMap { [address($0.words), address($0.wide)] }
        }
    }

    private func expectSameColumns(_ reopened: IndexStore, _ original: IndexStore) {
        #expect(reopened.read { $0.parent } == original.read { $0.parent })
        #expect(reopened.read { $0.firstChild } == original.read { $0.firstChild })
        #expect(reopened.read { $0.nextSibling } == original.read { $0.nextSibling })
        #expect(reopened.read { $0.nameStart } == original.read { $0.nameStart })
        #expect(reopened.read { $0.nameLength } == original.read { $0.nameLength })
        #expect(reopened.read { $0.names } == original.read { $0.names })
        #expect(reopened.read { $0.sizes.totals.bytes } == original.read { $0.sizes.totals.bytes })
        #expect(reopened.read { $0.sizes.totals.allocated } == original.read { $0.sizes.totals.allocated })
        #expect(reopened.read { $0.sizes.files.bytes } == original.read { $0.sizes.files.bytes })
        #expect(reopened.read { $0.sizes.files.allocated } == original.read { $0.sizes.files.allocated })
        #expect(reopened.read { $0.sizes.totals.files } == original.read { $0.sizes.totals.files })
        #expect(reopened.read { $0.mtime } == original.read { $0.mtime })
        #expect(reopened.read { $0.fileKey } == original.read { $0.fileKey })
        #expect(reopened.read { $0.flags } == original.read { $0.flags })
    }

    @Test(arguments: [IndexFileDetail.allFiles, .searchableFiles])
    func aBurstAfterLoadingKeepsEveryColumnBufferAndPersistsAllItems(detail: IndexFileDetail) throws {
        let tree = try TestTree("state/")
        let count = 200_000, burst = 4096
        try IndexPersistence.save(fixture(files: count, detail: detail), eventID: 1, excluded: [], to: tree.url("state/index.sealed"), storage: .shared)
        let (loaded, _) = try IndexPersistence.load(from: tree.url("state/index.sealed"), storage: .shared)
        try #require(loaded.read { $0.count } == count + 1)
        let buffers = addresses(loaded)
        let first = Int32(loaded.read { $0.count })
        append(count..<(count + burst), to: loaded)
        loaded.write { $0.integrateNew(from: first) }
        #expect(addresses(loaded) == buffers)
        #expect(loaded.read { $0.count } == count + burst + 1)
        #expect(loaded.read { $0.sizes[0].files } == count + burst)
        let total = Int64(count + burst) * Int64(count + burst + 1) / 2
        #expect(loaded.read { $0.sizes[0].bytes } == total)
        for number in [0, 5, 6, count - 1, count, count + burst - 1] {
            let id = try #require(loaded.read { $0.lookup("/synthetic/file-\(number).txt") })
            #expect(loaded.read { $0.sizes[Int(id)].bytes } == Int64(number + 1))
            #expect(loaded.read { $0.mtime[Int(id)] } == UInt32(number))
            #expect(loaded.read { $0.fileKey[Int(id)] } == UInt32(number + 1))
        }
        #expect(loaded.read { $0.flags[6] } & IndexStore.Flag.symlink != 0)
        #expect(loaded.read { $0.flags[7] } & IndexStore.Flag.hidden != 0)
        try IndexPersistence.save(loaded, eventID: 2, excluded: [], to: tree.url("state/new.sealed"), storage: .shared)
        let (reopened, header) = try IndexPersistence.load(from: tree.url("state/new.sealed"), storage: .shared)
        #expect(header.eventID == 2)
        #expect(reopened.read { $0.count } == loaded.read { $0.count })
        #expect(reopened.read { $0.sizes[0].bytes } == total)
        expectSameColumns(reopened, loaded)
        #expect(reopened.read { $0.lookup("/synthetic/file-\(count + burst - 1).txt") } != nil)
        #expect(tree.snapshot() == ["state/", "state/index.sealed", "state/new.sealed"])
    }

    @Test func reservedCapacityIsNeverReadOrSavedAsFileEntries() throws {
        let tree = try TestTree("state/")
        let original = fixture(files: 10_000)
        try IndexPersistence.save(original, eventID: 42, excluded: ["/private"], to: tree.url("state/index.sealed"), storage: .shared)
        let (loaded, header) = try IndexPersistence.load(from: tree.url("state/index.sealed"), storage: .shared)
        try #require(loaded.read { $0.count } == original.read { $0.count })
        #expect(loaded.read { $0.names } == original.read { $0.names })
        #expect(loaded.read { $0.parent } == original.read { $0.parent })
        #expect(loaded.read { $0.flags } == original.read { $0.flags })
        #expect(loaded.read { $0.sizes.totals.files } == original.read { $0.sizes.totals.files })
        try IndexPersistence.save(loaded, eventID: 42, excluded: header.excluded, to: tree.url("state/reopened.sealed"), storage: .shared)
        let (resaved, _) = try IndexPersistence.load(from: tree.url("state/reopened.sealed"), storage: .shared)
        expectSameColumns(resaved, original)
        #expect(tree.snapshot() == ["state/", "state/index.sealed", "state/reopened.sealed"])
    }

    @Test(arguments: [0, 1, 4095, 4096, 8192])
    func emptySmallAndReserveBoundaryIndexesRoundTrip(_ entries: Int) throws {
        let tree = try TestTree("state/")
        let original = entries == 0 ? IndexStore() : fixture(files: entries - 1)
        try IndexPersistence.save(original, eventID: 42, excluded: ["/private"], to: tree.url("state/index.sealed"), storage: .shared)
        let (loaded, header) = try IndexPersistence.load(from: tree.url("state/index.sealed"), storage: .shared)
        try #require(loaded.read { $0.count } == entries)
        expectSameColumns(loaded, original)
        #expect(header.eventID == 42 && header.excluded == ["/private"])
        #expect(header.roots.map(\.path) == original.read { $0.roots }.map(\.path))
        try IndexPersistence.save(loaded, eventID: header.eventID, excluded: header.excluded, to: tree.url("state/reopened.sealed"), storage: .shared)
        let (resaved, _) = try IndexPersistence.load(from: tree.url("state/reopened.sealed"), storage: .shared)
        expectSameColumns(resaved, original)
        #expect(tree.snapshot() == ["state/", "state/index.sealed", "state/reopened.sealed"])
    }

    @Test func growthBeyondTheReserveStillPreservesEveryItemAndItsMetadata() throws {
        let tree = try TestTree("state/")
        let count = 4096, burst = 4096
        try IndexPersistence.save(fixture(files: count), eventID: 1, excluded: [], to: tree.url("state/index.sealed"), storage: .shared)
        let (loaded, _) = try IndexPersistence.load(from: tree.url("state/index.sealed"), storage: .shared)
        let first = Int32(loaded.read { $0.count })
        append(count..<(count + burst), to: loaded)
        loaded.write { $0.integrateNew(from: first) }
        #expect(loaded.read { $0.count } == count + burst + 1)
        #expect(loaded.read { $0.sizes[0].files } == count + burst)
        #expect(loaded.read { $0.sizes[0].bytes } == Int64(count + burst) * Int64(count + burst + 1) / 2)
        try IndexPersistence.save(loaded, eventID: 2, excluded: [], to: tree.url("state/new.sealed"), storage: .shared)
        let (reopened, _) = try IndexPersistence.load(from: tree.url("state/new.sealed"), storage: .shared)
        expectSameColumns(reopened, loaded)
        #expect(reopened.read { $0.lookup("/synthetic/file-\(count + burst - 1).txt") } != nil)
        #expect(tree.snapshot() == ["state/", "state/index.sealed", "state/new.sealed"])
    }

    @Test(arguments: ["shortColumn", "truncatedCiphertext", "badTag"])
    func truncatedAndUnauthenticatedIndexesAreRefusedWithoutChangingFiles(_ damage: String) throws {
        let tree = try TestTree("state/", "kept.txt")
        let file = tree.url("state/index.sealed")
        try LegacyIndexWriter.save(fixture(files: 10_000), eventID: 1, excluded: [], to: file, storage: .shared)
        if damage == "shortColumn" {
            // An authenticated but incomplete last column reaches the buffer's partial-read failure path.
            let plain = try #require(SecureStorage.Context.shared.read(file))
            try SecureStorage.Context.shared.write(Data(plain.dropLast(17)), to: file)
        } else {
            var encrypted = try Data(contentsOf: file)
            if damage == "truncatedCiphertext" { encrypted.removeLast(13) }
            else { encrypted[encrypted.count - 1] ^= 0x80 }
            try encrypted.write(to: file)
        }
        let before = try Data(contentsOf: file)
        #expect(throws: (any Error).self) { _ = try LegacyIndexSnapshot.load(from: file, storage: .shared) }
        #expect(try Data(contentsOf: file) == before)
        #expect(tree.text("kept.txt") == "kept.txt")
        #expect(tree.snapshot() == ["kept.txt", "state/", "state/index.sealed"])
    }

    @Test(arguments: [UInt64.max, UInt64(Int.max), UInt64(Int.max) + 1])
    func unrepresentableAndOversizedColumnLengthsAreRefusedBeforeAllocation(_ length: UInt64) throws {
        let tree = try TestTree("state/", "kept.txt")
        let file = tree.url("state/index.sealed")
        try LegacyIndexWriter.save(IndexStore(), eventID: 1, excluded: [], to: file, storage: .shared)
        var plain = try #require(SecureStorage.Context.shared.read(file))
        // With no roots or exclusions, the first column's count follows the 24-byte version-6 header.
        try #require(plain.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 24, as: UInt64.self) } == 0)
        withUnsafeBytes(of: length.littleEndian) { plain.replaceSubrange(24..<32, with: $0) }
        try SecureStorage.Context.shared.write(plain, to: file)
        let before = try Data(contentsOf: file)
        #expect(throws: (any Error).self) { _ = try LegacyIndexSnapshot.load(from: file, storage: .shared) }
        #expect(try Data(contentsOf: file) == before)
        #expect(tree.text("kept.txt") == "kept.txt")
        #expect(tree.snapshot() == ["kept.txt", "state/", "state/index.sealed"])
    }
}
