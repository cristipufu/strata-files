import Darwin
import Foundation
import StrataIndex

/// Compare the decoded index state under the two independent stores' read locks. No instrumentation
/// runs in the measured worker. Equal 16 KiB regions need only one comparison.
struct IndexDifference: Encodable {
    struct Field: Encodable {
        let name: String
        var changedValues = 0
        var differingBytes = 0
        var changedRegions16KiB = 0
    }

    var fields: [Field] = []
    private var ids = IndexSet()
    var changedEntryIDs: Int { ids.count }
    var differingBytes: Int { fields.reduce(0) { $0 + $1.differingBytes } }

    enum CodingKeys: CodingKey { case fields, changedEntryIDs, differingBytes }

    func encode(to encoder: Encoder) throws {
        var out = encoder.container(keyedBy: CodingKeys.self)
        try out.encode(fields, forKey: .fields)
        try out.encode(changedEntryIDs, forKey: .changedEntryIDs)
        try out.encode(differingBytes, forKey: .differingBytes)
    }

    init(before: IndexStore, after: IndexStore) {
        before.read { a in
            after.read { b in
                compare("parent", a.parent, b.parent)
                compare("firstChild", a.firstChild, b.firstChild)
                compare("nextSibling", a.nextSibling, b.nextSibling)
                compare("nameStart", a.nameStart, b.nameStart)
                compare("nameLength", a.nameLength, b.nameLength)
                compareSizes(a.sizes, b.sizes)
                compare("mtime", a.mtime, b.mtime)
                compare("fileKey", a.fileKey, b.fileKey)
                compare("flags", a.flags, b.flags)
                compare("names", a.names, b.names, entryColumn: false)
            }
        }
    }

    private mutating func compareSizes(_ a: IndexSizes, _ b: IndexSizes) {
        compareBytes("size", a.totals.bytes, b.totals.bytes)
        compareBytes("allocated", a.totals.allocated, b.totals.allocated)
        compare("fileCount", a.totals.files, b.totals.files, entryColumn: false)
        compareBytes("fileBytes", a.files.bytes, b.files.bytes)
        compareBytes("fileAllocated", a.files.allocated, b.files.allocated)
        // The size tables use separate positions. Report changed IDs in the shared hierarchy.
        for index in 0..<min(a.count, b.count) where a[index] != b[index] { ids.insert(index) }
        ids.insert(integersIn: min(a.count, b.count)..<max(a.count, b.count))
    }

    private mutating func compareBytes(_ name: String, _ a: IndexByteColumn, _ b: IndexByteColumn) {
        compare(name, a.words, b.words, entryColumn: false)
        compare(name + "64", a.wide, b.wide, entryColumn: false)
    }

    private mutating func compare<T>(_ name: String, _ a: IndexColumn<T>, _ b: IndexColumn<T>, entryColumn: Bool = true) {
        var field = Field(name: name)
        let width = MemoryLayout<T>.stride
        a.withUnsafeBufferPointer { left in
            b.withUnsafeBufferPointer { right in
                let l = UnsafeRawBufferPointer(left), r = UnsafeRawBufferPointer(right)
                let shared = min(l.count, r.count), length = max(l.count, r.count)
                for start in stride(from: 0, to: length, by: 16_384) {
                    let end = min(start + 16_384, length), commonEnd = min(end, shared)
                    if commonEnd == end, let first = l.baseAddress, let second = r.baseAddress,
                       memcmp(first + start, second + start, end - start) == 0 { continue }
                    field.changedRegions16KiB += 1
                    if start < commonEnd {
                        for i in stride(from: start, to: commonEnd, by: width) where left[i / width] != right[i / width] {
                            field.changedValues += 1
                            if entryColumn { ids.insert(i / width) }
                            for byte in i..<(i + width) where l[byte] != r[byte] { field.differingBytes += 1 }
                        }
                    }
                    let tail = max(start, shared)
                    if tail < end {
                        field.changedValues += (end - tail) / width
                        field.differingBytes += end - tail
                        if entryColumn { ids.insert(integersIn: (tail / width)..<(end / width)) }
                    }
                }
            }
        }
        if field.changedValues > 0 { fields.append(field) }
    }
}
