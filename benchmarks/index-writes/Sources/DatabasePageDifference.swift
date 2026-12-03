import Darwin
import Foundation
import IndexBenchMetrics
import SQLCipher

/// Read a diagnostic clone after the measured process has finished. SQLCipher's dbstat table maps
/// main-file pages to B-trees. Freelist and pointer-map pages can have no B-tree owner.
nonisolated final class IndexDatabaseClone {
    let url: URL
    private let database: OpaquePointer

    init(url: URL, key: Data) throws {
        var connection: OpaquePointer?
        guard sqlite3_open_v2(url.path, &connection, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK,
              let connection else {
            sqlite3_close(connection)
            throw BenchError("Could not open the diagnostic clone read-only")
        }
        let rawKey = "x'" + key.map { String(format: "%02x", $0) }.joined() + "'"
        guard sqlite3_key(connection, rawKey, Int32(rawKey.utf8.count)) == SQLITE_OK else {
            sqlite3_close(connection)
            throw BenchError("Could not unlock the diagnostic clone")
        }
        self.url = url
        database = connection
    }

    deinit { sqlite3_close(database) }

    private func rows(_ sql: String, visit: (OpaquePointer) throws -> Void) throws {
        var result: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &result, nil) == SQLITE_OK, let statement = result else {
            throw BenchError("Cannot read diagnostic page information: " + String(cString: sqlite3_errmsg(database)))
        }
        defer { sqlite3_finalize(statement) }
        var status = sqlite3_step(statement)
        while status == SQLITE_ROW {
            try visit(statement)
            status = sqlite3_step(statement)
        }
        guard status == SQLITE_DONE else { throw BenchError("Incomplete diagnostic page information") }
    }

    func pageSize() throws -> Int {
        var size = 0
        try rows("PRAGMA page_size") { size = Int(sqlite3_column_int($0, 0)) }
        guard (512...65536).contains(size), size.nonzeroBitCount == 1 else { throw BenchError("Invalid database page size") }
        return size
    }

    func owners(of pages: [Int], pageBytes: Int) throws -> [Int: String] {
        guard !pages.isEmpty else { return [:] }
        let selected = Set(pages)
        var owners: [Int: String] = [:]
        try rows("SELECT pageno, name FROM dbstat") { statement in
            let page = Int(sqlite3_column_int64(statement, 0))
            if selected.contains(page), let name = sqlite3_column_text(statement, 1) {
                owners[page] = String(cString: name)
            }
        }
        let systemPages = selected.subtracting(owners.keys)
        if !systemPages.isEmpty {
            let layout = "SELECT page_count, freelist_count, auto_vacuum FROM pragma_page_count, pragma_freelist_count, pragma_auto_vacuum"
            try rows(layout) { statement in
                let count = Int(sqlite3_column_int64(statement, 0))
                let free = sqlite3_column_int64(statement, 1)
                let usesPointerMap = sqlite3_column_int(statement, 2) != 0
                for page in systemPages where page <= count {
                    if page == 0x4000_0000 / pageBytes + 1 {
                        owners[page] = "lock-byte page"
                    } else if usesPointerMap && free == 0 {
                        owners[page] = "pointer map"
                    } else if !usesPointerMap && free > 0 {
                        owners[page] = "freelist"
                    }
                }
            }
        }
        return owners
    }
}

struct DatabasePageDifference: Encodable {
    let pageBytes: Int
    let changedPages: Int
    let pagesByOwner: [String: Int]

    init(before: IndexDatabaseClone, after: IndexDatabaseClone) throws {
        let width = try before.pageSize()
        guard try after.pageSize() == width else { throw BenchError("Database page size changed across the checkpoint") }
        let first = try Data(contentsOf: before.url, options: .mappedIfSafe)
        let last = try Data(contentsOf: after.url, options: .mappedIfSafe)
        guard first.count % width == 0, last.count % width == 0 else { throw BenchError("Incomplete database page") }
        let pages = first.withUnsafeBytes { (a: UnsafeRawBufferPointer) in
            last.withUnsafeBytes { (b: UnsafeRawBufferPointer) in
                stride(from: 0, to: max(a.count, b.count), by: width).compactMap { offset -> Int? in
                    if offset < min(a.count, b.count), let l = a.baseAddress, let r = b.baseAddress,
                       memcmp(l + offset, r + offset, width) == 0 { return nil }
                    return offset / width + 1
                }
            }
        }
        let old = try before.owners(of: pages, pageBytes: width), new = try after.owners(of: pages, pageBytes: width)
        var owners: [String: Int] = [:]
        for page in pages {
            let from = old[page] ?? (page > first.count / width ? "absent" : "no dbstat owner")
            let to = new[page] ?? (page > last.count / width ? "absent" : "no dbstat owner")
            owners[from == to ? to : "\(from) → \(to)", default: 0] += 1
        }
        pageBytes = width
        changedPages = pages.count
        pagesByOwner = owners
    }
}
