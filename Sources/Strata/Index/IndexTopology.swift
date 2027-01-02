/// Read-only links and names for validation and renumbering. A live store lends
/// these columns under its lock. An import lends them from a temporary mapping.
nonisolated struct IndexTopology: ~Copyable {
    typealias Root = (id: Int32, path: String)
    private typealias Flag = IndexStore.Flag

    let roots: [Root]
    let parent: UnsafeBufferPointer<Int32>
    let firstChild: UnsafeBufferPointer<Int32>
    let nextSibling: UnsafeBufferPointer<Int32>
    let nameStart: UnsafeBufferPointer<UInt32>
    let nameLength: UnsafeBufferPointer<UInt16>
    let flags: UnsafeBufferPointer<UInt16>
    let names: UnsafeBufferPointer<UInt8>

    var count: Int { parent.count }
    func isLive(_ id: Int32) -> Bool { flags[Int(id)] & Flag.deleted == 0 }
    func isDirectory(_ id: Int32) -> Bool { flags[Int(id)] & Flag.directory != 0 }
    func isNoise(_ id: Int32) -> Bool { flags[Int(id)] & Flag.noise != 0 }

    func isOpaquePackage(_ id: Int32) -> Bool {
        let i = Int(id)
        return flags[i] & Flag.package != 0
            && IndexStore.Storage.isOpaquePackage(named: String(decoding: name(i), as: UTF8.self))
    }

    func name(_ index: Int) -> UnsafeBufferPointer<UInt8> {
        let start = Int(nameStart[index])
        return UnsafeBufferPointer(rebasing: names[start..<(start + Int(nameLength[index]))])
    }
}

nonisolated extension IndexStore.Storage {
    func withTopology<T>(_ body: (borrowing IndexTopology) throws -> T) rethrows -> T {
        try withColumns { columns in
            try firstChild.withUnsafeBufferPointer { first in
                try nextSibling.withUnsafeBufferPointer { next in
                    try body(IndexTopology(roots: roots, parent: columns.parent, firstChild: first, nextSibling: next,
                                           nameStart: columns.nameStart, nameLength: columns.nameLength,
                                           flags: columns.flags, names: columns.names))
                }
            }
        }
    }
}
