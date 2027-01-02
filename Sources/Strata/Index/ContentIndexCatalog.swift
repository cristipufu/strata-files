import Foundation

/// A projection of the document rows. Earlier readers continue to use the original body
/// format. A writer that knows only about bodies invalidates the corresponding entries too.
nonisolated struct ContentIndexCatalog {
    private static let maximumBytes = 16 * 1024
    private let put: IndexDatabase.Statement

    init(writing database: IndexDatabase) throws {
        try database.execute("CREATE TABLE IF NOT EXISTS catalog(id INTEGER PRIMARY KEY, entry BLOB NOT NULL)")
        try database.execute("""
            CREATE TRIGGER IF NOT EXISTS catalog_insert AFTER INSERT ON documents
            BEGIN DELETE FROM catalog WHERE id = NEW.id; END
            """)
        try database.execute("""
            CREATE TRIGGER IF NOT EXISTS catalog_update AFTER UPDATE ON documents
            BEGIN DELETE FROM catalog WHERE id IN (OLD.id, NEW.id); END
            """)
        try database.execute("""
            CREATE TRIGGER IF NOT EXISTS catalog_delete AFTER DELETE ON documents
            BEGIN DELETE FROM catalog WHERE id = OLD.id; END
            """)
        put = try database.prepare("INSERT OR REPLACE INTO catalog(id, entry) VALUES(?, ?)")
    }

    func store(_ entry: Data, for id: Int) throws {
        guard (1...Self.maximumBytes).contains(entry.count) else { throw ContentIndexDatabase.Failure.invalidIndex }
        try put.integer(id, at: 1)
        try entry.withUnsafeBytes { try put.write(bytes: $0, at: 2) }
    }

    static func exists(in database: IndexDatabase) throws -> Bool {
        try database.prepare("SELECT 1 FROM sqlite_schema WHERE type='table' AND name='catalog'").next()
    }

    /// Drive the join from documents. A missing or malformed summary falls back to one
    /// validated body. An orphan summary cannot add a file to the index.
    static func read(in database: IndexDatabase, maximumDocumentBytes: Int,
                     accept: (Int, Data) throws -> Bool, fallback: (Int, Data?) throws -> Void) throws {
        let rows = try database.prepare("""
            SELECT d.id, typeof(d.body) = 'blob' AND length(d.body) BETWEEN 1 AND \(maximumDocumentBytes),
                   typeof(c.entry) = 'blob' AND length(c.entry) BETWEEN 1 AND \(maximumBytes), c.entry
            FROM documents d LEFT JOIN catalog c ON d.id = c.id
            """)
        let body = try database.prepare("SELECT body FROM documents WHERE id = ?")
        while try rows.next() {
            try Task.checkCancellation()
            try autoreleasepool {
                let id = try rows.integer(at: 0)
                guard id > 0, id < Int.max else { throw ContentIndexDatabase.Failure.invalidIndex }
                guard try rows.integer(at: 1) == 1 else { return try fallback(id, nil) }
                if try rows.integer(at: 2) == 1, try accept(id, rows.data(at: 3)) { return }
                defer { body.reset() }
                try body.integer(id, at: 1)
                guard try body.next() else { throw ContentIndexDatabase.Failure.invalidIndex }
                try fallback(id, body.data(at: 0))
            }
        }
    }
}
