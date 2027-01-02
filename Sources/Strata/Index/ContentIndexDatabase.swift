import Foundation
import StrataModel
import StrataSupport

/// The content index has its own encryption key, directory lock and revision. Only the content
/// indexer knows how to interpret a document. No cursor or connection crosses that boundary.
package nonisolated struct ContentIndexDatabase: Sendable {
    package enum Revision: Equatable, Sendable {
        case empty
        case snapshot(FileIdentity)
        case database(UUID)
    }

    package enum Failure: Error { case changed, invalidIndex }

    package enum Change {
        case document(Data?)
        case summary(Data)
    }

    private struct Header: Codable {
        let version: Int
        let embeddings: Int
        let sentences: Bool
        let revision: UUID
    }

    package static let name = "index-v4.sealed"
    private static let snapshot = "index.sealed"
    private static let plaintext = "index.plist"
    private static let version = 4
    private static let lockTimeout: Duration = .seconds(2)
    private static let maximumSnapshotBytes = 1 << 30
    private static let maximumDocumentBytes = 4 << 20
    private static let maximumHeaderBytes = 4 << 10

    private let file: URL
    private let storage: SecureStorage.Context
    private let embeddings: Int
    private let sentences: Bool

    package init(directory: URL, storage: SecureStorage.Context, embeddings: Int, sentences: Bool) {
        file = directory.appending(path: Self.name, directoryHint: .notDirectory)
        self.storage = storage
        self.embeddings = embeddings
        self.sentences = sentences
    }

    private func withFiles<T>(_ access: IndexDatabaseFiles.Access, missing: (POSIXError) throws -> T,
                              _ work: (IndexDatabaseFiles) throws -> T) throws -> T {
        // Use the physical spelling for O_NOFOLLOW_ANY, and the original storage-relative
        // spelling for key derivation and authentication of old snapshots.
        let physical = URL(filePath: PathSpelling.system(file.path), directoryHint: .notDirectory)
        let deadline = ContinuousClock.now + Self.lockTimeout
        var opened = false
        do {
            return try IndexDatabaseFiles.withAccess(to: physical, access, checkCancellation: {
                try Task.checkCancellation()
                guard ContinuousClock.now < deadline else { throw POSIXError(.EBUSY) }
            }) { files in
                opened = true
                try Task.checkCancellation()
                return try work(files)
            }
        } catch let error as POSIXError where !opened && error.code == .ENOENT {
            return try missing(error)
        }
    }

    /// An invalid payload still occupies its ID and counts towards the reader's file limit.
    package func load(snapshot: (Data) throws -> Void, document: (Int, Data?) throws -> Void) throws -> Revision {
        try load(catalog: nil, snapshot: snapshot, document: document)
    }

    package func load(catalog: ((Int, Data) throws -> Bool)?, snapshot: (Data) throws -> Void,
                      document: (Int, Data?) throws -> Void) throws -> Revision {
        try withFiles(.shared, missing: { _ in .empty }) { files in
            // Early builds kept a plaintext copy. Never follow a link at the cache directory.
            try files.remove(format: .plain, named: Self.plaintext)
            // A previous launch may have rebuilt successfully while an interrupted import
            // was still too new to sweep. Writers hold the directory exclusively.
            try files.sweepStaleTemporaries()
            guard try files.identity(of: Self.name) != nil else {
                return try readSnapshot(files, snapshot)
            }
            let database = try IndexDatabase(file: files.url, key: storage.databaseKey(for: file))
            return try database.transaction(writing: false) {
                let header = try header(in: database)
                if accepts(header) {
                    if let catalog, try ContentIndexCatalog.exists(in: database) {
                        try ContentIndexCatalog.read(in: database, maximumDocumentBytes: Self.maximumDocumentBytes,
                                                     accept: catalog, fallback: document)
                    } else {
                        try readDocuments(in: database, document)
                    }
                }
                return .database(header.revision)
            }
        }
    }

    private func readSnapshot(_ files: IndexDatabaseFiles, _ consume: (Data) throws -> Void) throws -> Revision {
        for suffix in IndexDatabase.recoverySuffixes {
            guard try files.identity(of: Self.name + suffix) == nil else { throw Failure.invalidIndex }
        }
        guard let identity = try files.identity(of: Self.snapshot) else { return .empty }
        let url = file.deletingLastPathComponent().appending(path: Self.snapshot)
        let reader = try SecureStorage.Reader(url: url, storage: storage)
        if reader.maximumLength <= Self.maximumSnapshotBytes {
            let data = try reader.readToEnd { try Task.checkCancellation() }
            try Task.checkCancellation()
            try consume(data)
        } else {
            // An oversized legacy cache can be rebuilt from the documents. An unreadable
            // one must still be distinguished from an authenticated cache miss.
            try reader.verifyToEnd { try Task.checkCancellation() }
        }
        guard try files.identity(of: Self.snapshot) == identity else { throw Failure.changed }
        return .snapshot(identity)
    }

    private func readDocuments(in database: IndexDatabase, _ consume: (Int, Data?) throws -> Void) throws {
        let rows = try database.prepare("SELECT id, typeof(body) = 'blob', length(body), body FROM documents")
        while try rows.next() {
            try Task.checkCancellation()
            let id = try rows.integer(at: 0)
            guard id > 0, id < Int.max else { throw Failure.invalidIndex }
            guard try rows.integer(at: 1) == 1, try (1...Self.maximumDocumentBytes).contains(rows.integer(at: 2)) else {
                try consume(id, nil)
                continue
            }
            try autoreleasepool { try consume(id, rows.data(at: 3)) }
        }
    }

    /// A snippet belongs to the revision that ranked the document. Read only the winning
    /// IDs in one transaction so a replaced row can never supply an older result's text.
    package func readDocuments(_ ids: [Int], at revision: Revision, document: (Int, Data) throws -> Void) throws {
        guard !ids.isEmpty else { return }
        guard case .database = revision else { throw Failure.changed }
        try withFiles(.shared, missing: { _ in throw Failure.changed }) { files in
            guard try files.identity(of: Self.name) != nil else { throw Failure.changed }
            let database = try IndexDatabase(file: files.url, key: storage.databaseKey(for: file))
            try database.transaction(writing: false) {
                let header = try header(in: database)
                guard accepts(header), revision == .database(header.revision) else { throw Failure.changed }
                let row = try database.prepare("""
                    SELECT body FROM documents
                    WHERE id = ? AND typeof(body) = 'blob' AND length(body) BETWEEN 1 AND \(Self.maximumDocumentBytes)
                    """)
                for id in ids {
                    try Task.checkCancellation()
                    guard id > 0, id < Int.max else { throw Failure.invalidIndex }
                    defer { row.reset() }
                    try row.integer(id, at: 1)
                    guard try row.next() else { throw Failure.invalidIndex }
                    try autoreleasepool { try document(id, row.data(at: 0)) }
                }
            }
        }
    }

    /// The caller streams one document at a time, including on the first save of an old snapshot.
    /// A deletion has no payload. Each commit replaces exactly the revision the writer loaded.
    package func commit(replacing expected: Revision,
                        changes: (_ write: (Int, Data?) throws -> Void) throws -> Void) throws -> Revision {
        try commitRows(replacing: expected) { rows in
            try changes { id, data in try rows.apply(id, .document(data)) }
        }
    }

    package func commitDocuments(replacing expected: Revision,
                                 changes: (_ write: (Int, Change) throws -> Void) throws -> Void) throws -> Revision {
        try commitRows(replacing: expected) { rows in try changes(rows.apply) }
    }

    private func commitRows(replacing expected: Revision, _ write: (Writer) throws -> Void) throws -> Revision {
        let key = try storage.databaseKey(for: file)
        if expected == .empty { storage.makeFolder(file.deletingLastPathComponent()) }
        return try withFiles(.exclusive, missing: { error in
            guard expected == .empty else { throw Failure.changed }
            throw error
        }) { files in
            if try files.identity(of: Self.name) == nil { try checkSource(files, replacing: expected) }
            return try files.write(key: key, rebuilding: false) { database, creating in
                let revision = try database.transaction(writing: true) {
                    if creating {
                        try create(in: database)
                    } else {
                        try checkRevision(in: database, replacing: expected)
                    }
                    try write(Writer(database))
                    try Task.checkCancellation()
                    return try advanceRevision(in: database)
                }
                // Older versions can replace their snapshot during the import without
                // taking this directory lock. Check again before publishing the private file.
                if creating { try checkSource(files, replacing: expected) }
                return revision
            }
        }
    }

    private func checkSource(_ files: IndexDatabaseFiles, replacing expected: Revision) throws {
        let existing = try files.identity(of: Self.snapshot).map(Revision.snapshot) ?? .empty
        guard expected == existing else { throw Failure.changed }
    }

    private func create(in database: IndexDatabase) throws {
        try database.execute("CREATE TABLE metadata(id INTEGER PRIMARY KEY CHECK(id = 1), value BLOB NOT NULL)")
        try database.execute("CREATE TABLE documents(id INTEGER PRIMARY KEY, body BLOB NOT NULL)")
    }

    private func accepts(_ header: Header) -> Bool {
        header.embeddings == embeddings && header.sentences == sentences
    }

    private func header(in database: IndexDatabase) throws -> Header {
        let row = try database.prepare("""
            SELECT value FROM metadata
            WHERE id = 1 AND typeof(value) = 'blob' AND length(value) BETWEEN 1 AND \(Self.maximumHeaderBytes)
            """)
        guard try row.next() else { throw Failure.invalidIndex }
        let header = try PropertyListDecoder().decode(Header.self, from: row.data(at: 0))
        guard header.version == Self.version else { throw Failure.invalidIndex }
        return header
    }

    private func checkRevision(in database: IndexDatabase, replacing expected: Revision) throws {
        let header = try header(in: database)
        guard .database(header.revision) == expected else { throw Failure.changed }
        // Embeddings from different models cannot be searched together. A read alone changes nothing.
        if !accepts(header) { try database.execute("DELETE FROM documents") }
    }

    private struct Writer {
        private let catalog: ContentIndexCatalog
        private let put: IndexDatabase.Statement
        private let remove: IndexDatabase.Statement

        init(_ database: IndexDatabase) throws {
            catalog = try ContentIndexCatalog(writing: database)
            put = try database.prepare("""
                INSERT INTO documents(id, body) VALUES(?, ?)
                ON CONFLICT(id) DO UPDATE SET body=excluded.body
                """)
            remove = try database.prepare("DELETE FROM documents WHERE id=?")
        }

        func apply(_ id: Int, _ change: Change) throws {
            try Task.checkCancellation()
            guard id > 0, id < Int.max else { throw Failure.invalidIndex }
            switch change {
            case .summary(let entry):
                try catalog.store(entry, for: id)
            case .document(.some(let data)):
                guard (1...ContentIndexDatabase.maximumDocumentBytes).contains(data.count) else { throw Failure.invalidIndex }
                try put.integer(id, at: 1)
                try data.withUnsafeBytes { try put.write(bytes: $0, at: 2) }
            case .document(nil):
                try remove.integer(id, at: 1)
                try remove.run()
            }
        }
    }

    private func advanceRevision(in database: IndexDatabase) throws -> Revision {
        let header = Header(version: Self.version, embeddings: embeddings, sentences: sentences, revision: UUID())
        let statement = try database.prepare("INSERT OR REPLACE INTO metadata(id, value) VALUES (1, ?)")
        let data = try PropertyListEncoder().encode(header)
        try data.withUnsafeBytes { try statement.write(bytes: $0, at: 1) }
        return .database(header.revision)
    }

    package func size() throws -> Int64 {
        try withFiles(.shared, missing: { _ in 0 }) { files in
            guard let status = try files.status(of: Self.name) ?? files.status(of: Self.snapshot),
                  status.st_mode & S_IFMT == S_IFREG else { return 0 }
            return status.st_size
        }
    }

    package func remove() throws {
        try withFiles(.exclusive, missing: { _ in }) { files in
            // If cleanup stops partway through, never expose an older snapshot as the latest copy.
            try files.remove(format: .plain, named: Self.plaintext)
            try files.remove(format: .sealedSnapshot, named: Self.snapshot)
            try files.remove(format: .database)
        }
    }
}
