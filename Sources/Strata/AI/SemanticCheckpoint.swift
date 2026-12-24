import Foundation
import StrataIndex

nonisolated struct SemanticCheckpoint: Sendable {
    struct Change: Sendable {
        let id: Int
        let document: StoredDocument?
    }

    enum Records: Sendable {
        case changes([Change])
        // Only the first save of a v3 snapshot needs the whole corpus. Stream it into a private
        // database so a restart never sees a partial import, or needs a second array of documents.
        case importing(SemanticCorpus, rows: [(path: String, id: Int)])
    }

    let replacing: ContentIndexDatabase.Revision
    let paths: Set<String>
    let records: Records

    func forEach(_ write: (Int, Data?) throws -> Void) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        switch records {
        case .changes(let changes):
            for change in changes {
                try Task.checkCancellation()
                try autoreleasepool { try write(change.id, change.document.map(encoder.encode)) }
            }
        case .importing(let corpus, let rows):
            for (path, id) in rows {
                try Task.checkCancellation()
                try autoreleasepool {
                    guard let document = corpus.document(at: path) else { throw ContentIndexDatabase.Failure.invalidIndex }
                    try write(id, encoder.encode(document))
                }
            }
        }
    }
}

/// A database ID belongs to one path until its deletion commits. Passage row numbers are
/// transient and can be reused as soon as the live document changes.
nonisolated struct SemanticLibrary: Sendable {
    private static let maximumDocumentsPerBatch = 512
    private static let maximumPassagesPerBatch = 2048

    private(set) var corpus: SemanticCorpus
    private var ids: [String: Int] = [:]
    private var lastID = 0
    private var unusableRows: [Int] = []
    private var pending: Set<String> = []
    private var deletions: Set<String> = []
    var revision: ContentIndexDatabase.Revision = .empty

    init(sentences: Bool) { corpus = SemanticCorpus(sentences: sentences) }

    var hasChanges: Bool { !pending.isEmpty || !deletions.isEmpty }

    mutating func restore(_ record: IndexedFile.Pending, at path: String, id: Int?) throws {
        if let id {
            guard ids[path] == nil else { throw ContentIndexDatabase.Failure.invalidIndex }
            ids[path] = id
            lastID = max(lastID, id)
        } else {
            // A legacy document already exists on disk. Give it an ID now so a deletion
            // before the first import counts, unlike a never-saved document.
            _ = try identifier(for: path)
        }
        corpus.store(record, at: path)
    }

    // Count malformed rows against the read limit. Reusing the slot on the next insertion
    // lets the scan repair the document even when the database is already at capacity.
    mutating func skipRow(_ id: Int) {
        unusableRows.append(id)
        lastID = max(lastID, id)
    }

    mutating func store(_ record: IndexedFile.Pending, at path: String) {
        corpus.store(record, at: path)
        markChanged(path)
    }

    mutating func remove(_ path: String) {
        if corpus.remove(path) { markChanged(path) }
    }

    private mutating func markChanged(_ path: String) {
        if corpus.files[path] != nil {
            deletions.remove(path)
            pending.insert(path)
        } else {
            pending.remove(path)
            // A new document forgotten before its first checkpoint has no durable row to remove.
            if ids[path] != nil { deletions.insert(path) }
        }
    }

    private var isImporting: Bool {
        if case .snapshot = revision { return true }
        return false
    }

    private mutating func identifier(for path: String) throws -> Int {
        if let id = ids[path] { return id }
        if let id = unusableRows.popLast() {
            ids[path] = id
            return id
        }
        guard lastID < Int.max - 1 else { throw ContentIndexDatabase.Failure.invalidIndex }
        lastID += 1
        ids[path] = lastID
        return lastID
    }

    private mutating func takeImport() throws -> SemanticCheckpoint {
        // Write successive IDs together. Enumerating another dictionary in hash order would
        // split pages and write some of them repeatedly while building the database.
        var rows: [(path: String, id: Int)] = []
        rows.reserveCapacity(corpus.files.count)
        for path in corpus.files.keys { rows.append((path, try identifier(for: path))) }
        rows.sort { $0.id < $1.id }
        let paths = pending.union(deletions)
        pending = []
        deletions = []
        return SemanticCheckpoint(replacing: revision, paths: paths, records: .importing(corpus, rows: rows))
    }

    mutating func takeCheckpoint() throws -> SemanticCheckpoint {
        if isImporting { return try takeImport() }

        // Delete before inserting so every intermediate commit respects the file limit.
        var paths = Set(deletions.prefix(Self.maximumDocumentsPerBatch))
        var changes: [SemanticCheckpoint.Change] = []
        for path in paths {
            guard let id = ids[path] else { throw ContentIndexDatabase.Failure.invalidIndex }
            changes.append(.init(id: id, document: nil))
        }
        var passages = 0
        for path in pending.prefix(Self.maximumDocumentsPerBatch - changes.count) {
            let count = corpus.files[path]?.chunks.count ?? 0
            if !changes.isEmpty && passages + count > Self.maximumPassagesPerBatch { break }
            guard let document = corpus.document(at: path) else { throw ContentIndexDatabase.Failure.invalidIndex }
            let id = try identifier(for: path)
            changes.append(.init(id: id, document: document))
            paths.insert(path)
            passages += count
        }
        pending.subtract(paths)
        deletions.subtract(paths)
        return SemanticCheckpoint(replacing: revision, paths: paths, records: .changes(changes))
    }

    mutating func committed(_ checkpoint: SemanticCheckpoint, as revision: ContentIndexDatabase.Revision) {
        self.revision = revision
        for path in checkpoint.paths where corpus.files[path] == nil && !deletions.contains(path) { ids[path] = nil }
    }

    mutating func retry(_ checkpoint: SemanticCheckpoint) {
        // A refresh may have edited, removed or reinserted the path during the failed save.
        // Take its current value on retry, never the older bytes.
        for path in checkpoint.paths { markChanged(path) }
    }
}
