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
    var missingSummaries: [Int: StoredDocument.Summary] = [:]

    func forEach(_ write: (Int, ContentIndexDatabase.Change) throws -> Void) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        // Build a missing catalog on the next real edit, never during an unchanged pass.
        // Replacements and deletions below invalidate any earlier summary for the same ID.
        for (id, summary) in missingSummaries {
            try Task.checkCancellation()
            try autoreleasepool { try write(id, .summary(encoder.encode(summary))) }
        }
        func replace(_ id: Int, with document: StoredDocument?) throws {
            try write(id, .document(document.map(encoder.encode)))
            if let document { try write(id, .summary(encoder.encode(document.summary))) }
        }
        switch records {
        case .changes(let changes):
            for change in changes {
                try Task.checkCancellation()
                try autoreleasepool { try replace(change.id, with: change.document) }
            }
        case .importing(let corpus, let rows):
            for (path, id) in rows {
                try Task.checkCancellation()
                try autoreleasepool {
                    guard let document = corpus.document(at: path) else { throw ContentIndexDatabase.Failure.invalidIndex }
                    try replace(id, with: document)
                }
            }
        }
    }
}

/// The catalog keeps a stamp and a passage count until a query asks for that document.
/// Unsaved documents always belong to the corpus.
private nonisolated struct SemanticCatalog: Sendable {
    private struct Entry {
        let stamp: FileStamp
        let passages: Int
        var searchable: Bool { passages > 0 }
    }

    private var entries: [String: Entry] = [:]
    private(set) var indexedCount = 0

    var paths: some Collection<String> { entries.keys }
    var count: Int { entries.count }

    func stamp(at path: String) -> FileStamp? { entries[path]?.stamp }

    func passageCount(at path: String) -> Int { entries[path]?.passages ?? 0 }

    mutating func insert(_ path: String, stamp: FileStamp, passages: Int) {
        let entry = Entry(stamp: stamp, passages: passages)
        let previous = entries.updateValue(entry, forKey: path)
        if previous?.searchable == true { indexedCount -= 1 }
        if entry.searchable { indexedCount += 1 }
    }

    @discardableResult
    mutating func remove(_ path: String) -> Bool {
        guard let entry = entries.removeValue(forKey: path) else { return false }
        if entry.searchable { indexedCount -= 1 }
        return true
    }

    func matches(_ file: IndexedFile, at path: String) -> Bool {
        guard let entry = entries[path] else { return false }
        return entry.stamp == file.stamp && entry.passages == file.chunks.count
    }
}

/// A database ID belongs to one path until its deletion commits. Passage row numbers are
/// transient and can be reused as soon as the live document changes.
nonisolated struct SemanticLibrary: Sendable {
    private static let maximumDocumentsPerBatch = 512
    private static let maximumPassagesPerBatch = 2048

    private(set) var corpus: SemanticCorpus
    private var saved = SemanticCatalog()
    private var missingSummaries: [Int: StoredDocument.Summary] = [:]
    private var ids: [String: Int] = [:]
    private var lastID = 0
    private var unusableRows: [Int] = []
    private var pending: Set<String> = []
    private var deletions: Set<String> = []
    var revision: ContentIndexDatabase.Revision = .empty

    init(sentences: Bool) { corpus = SemanticCorpus(sentences: sentences) }

    var hasChanges: Bool { !pending.isEmpty || !deletions.isEmpty }

    var documentCount: Int { saved.count + corpus.files.count }
    var indexedFileCount: Int { saved.indexedCount + corpus.indexedFileCount }
    var needsPassages: Bool { saved.indexedCount > 0 }
    var paths: [String] { Array(saved.paths) + corpus.files.keys }

    func stamp(at path: String) -> FileStamp? {
        corpus.files[path]?.stamp ?? saved.stamp(at: path)
    }

    mutating func restore(_ summary: StoredDocument.Summary, stamp: FileStamp, id: Int) throws {
        let path = PathSpelling.short(summary.path)
        guard ids[path] == nil else { throw ContentIndexDatabase.Failure.invalidIndex }
        ids[path] = id
        lastID = max(lastID, id)
        saved.insert(path, stamp: stamp, passages: summary.passages)
    }

    mutating func restore(_ record: IndexedFile.Pending, at path: String, id: Int?, detail: SemanticDetail = .passages) throws {
        if let id {
            if detail == .catalog {
                let summary = StoredDocument.Summary(path: path, size: record.stamp.size, modified: record.stamp.modified,
                                                     passages: record.chunks.count)
                try restore(summary, stamp: record.stamp, id: id)
                missingSummaries[id] = summary
                return
            }
            guard ids[path] == nil else { throw ContentIndexDatabase.Failure.invalidIndex }
            ids[path] = id
            lastID = max(lastID, id)
        } else {
            // A legacy document already exists on disk. Give it an ID now so a deletion
            // before the first import counts, unlike a never-saved document.
            _ = try identifier(for: path)
        }
        corpus.store(record, at: path, retainingText: id == nil)
    }

    func excerptRequest(at path: String, position: Int) -> (id: Int, request: SemanticPassage.Request)? {
        guard let id = ids[path], let file = corpus.files[path], file.chunks.indices.contains(position) else { return nil }
        return (id, SemanticPassage.Request(path: path, stamp: file.stamp, position: position))
    }

    /// A small folder fits in a single bounded read. For larger sets a sequential scan
    /// avoids a separate database lookup per document. Repeated queries reuse warm rows.
    func passagesNeeded(in folder: String?) -> SemanticDetail? {
        guard needsPassages else { return nil }
        guard let folder else { return .passages }
        var paths: [Int: String] = [:]
        var remaining = Self.maximumPassagesPerBatch
        let scope = ContentIndexScope.Folder(folder)
        for path in saved.paths where scope.contains(path) {
            let count = saved.passageCount(at: path)
            guard count > 0 else { continue }
            guard paths.count < Self.maximumDocumentsPerBatch, count <= remaining, let id = ids[path] else { return .passages }
            paths[id] = path
            remaining -= count
        }
        guard !paths.isEmpty else { return nil }
        if paths.count == saved.indexedCount { return .passages }
        return .selected(paths: paths, revision: revision)
    }

    /// Validate the entire selection before publishing any rows. Edits and deletions
    /// remove their paths from the catalog immediately, so those reads are obsolete.
    mutating func restoreSelection(from loaded: SemanticLibrary) throws {
        for (path, file) in loaded.corpus.files where saved.stamp(at: path) != nil {
            guard ids[path] == loaded.ids[path], saved.matches(file, at: path) else {
                throw ContentIndexDatabase.Failure.changed
            }
        }
        for (path, file) in loaded.corpus.files where saved.remove(path) {
            corpus.copy(file, at: path, from: loaded.corpus)
        }
    }

    mutating func releaseText() {
        guard case .database = revision, !hasChanges else { return }
        corpus.releaseText()
    }

    mutating func releasePassages() {
        guard case .database = revision, corpus.files.count > pending.count,
              let edits = corpus.retaining(pending) else { return }
        for (path, file) in corpus.files where !pending.contains(path) {
            saved.insert(path, stamp: file.stamp, passages: file.chunks.count)
        }
        corpus = edits
    }

    /// Only paths still in the catalog belong to this read. A newer edit or deletion may
    /// already have been saved while the reader was returning the previous revision.
    mutating func restorePassages(from loaded: consuming SemanticLibrary) throws {
        for path in saved.paths {
            guard ids[path] == loaded.ids[path], let file = loaded.corpus.files[path], saved.matches(file, at: path)
            else { throw ContentIndexDatabase.Failure.changed }
        }
        let obsolete = loaded.corpus.files.keys.filter { saved.stamp(at: $0) == nil && corpus.files[$0] == nil }
        for path in obsolete { loaded.corpus.remove(path) }
        for (path, file) in corpus.files {
            loaded.corpus.copy(file, at: path, from: corpus)
        }
        corpus = loaded.corpus
        saved = SemanticCatalog()
    }

    // Count malformed rows against the read limit. Reusing the slot on the next insertion
    // lets the scan repair the document even when the database is already at capacity.
    mutating func skipRow(_ id: Int) {
        unusableRows.append(id)
        lastID = max(lastID, id)
    }

    mutating func store(_ record: IndexedFile.Pending, at path: String) {
        saved.remove(path)
        corpus.store(record, at: path)
        markChanged(path)
    }

    mutating func remove(_ path: String) {
        if saved.remove(path) || corpus.remove(path) { markChanged(path) }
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
        return SemanticCheckpoint(replacing: revision, paths: paths, records: .changes(changes), missingSummaries: missingSummaries)
    }

    mutating func committed(_ checkpoint: SemanticCheckpoint, as revision: ContentIndexDatabase.Revision) {
        self.revision = revision
        missingSummaries = [:]
        for path in checkpoint.paths where corpus.files[path] == nil && !deletions.contains(path) { ids[path] = nil }
    }

    mutating func retry(_ checkpoint: SemanticCheckpoint) {
        // A refresh may have edited, removed or reinserted the path during the failed save.
        // Take its current value on retry, never the older bytes.
        for path in checkpoint.paths { markChanged(path) }
    }
}
