import Foundation
import StrataIndex

nonisolated protocol SemanticStorage: Sendable {
    func load() throws -> SemanticLibrary
    func commit(_ checkpoint: SemanticCheckpoint) throws -> ContentIndexDatabase.Revision
    func size() throws -> Int64
    func remove() throws
}

nonisolated struct SemanticDocumentStore: SemanticStorage {
    private static let embeddings = Embedder.revision
    private let directory: URL
    private let storage: SecureStorage.Context
    private let sentences: Bool
    private let maxFiles: Int
    private let maxChunks: Int

    init(configuration: SemanticIndex.Configuration) {
        directory = configuration.storeDirectory
        storage = configuration.storage
        sentences = configuration.sentenceEmbeddings
        maxFiles = configuration.maxFiles
        maxChunks = configuration.maxChunksPerFile
    }

    private var database: ContentIndexDatabase {
        ContentIndexDatabase(directory: directory, storage: storage, embeddings: Self.embeddings, sentences: sentences)
    }

    func load() throws -> SemanticLibrary {
        var library = SemanticLibrary(sentences: sentences)
        let decoder = PropertyListDecoder()
        var count = 0
        let revision = try database.load { data in
            library = try decoder.decode(Snapshot.self, from: data, configuration: self).library
        } document: { id, data in
            guard count < maxFiles else { throw ContentIndexDatabase.Failure.invalidIndex }
            count += 1
            // A document is independent. A bad payload cannot invalidate its neighbors.
            guard let data, let document = try? decoder.decode(StoredDocument.self, from: data, configuration: maxChunks),
                  let record = document.validated() else {
                library.skipRow(id)
                return
            }
            try library.restore(record, at: PathSpelling.short(document.path), id: id)
        }
        library.revision = revision
        return library
    }

    func commit(_ checkpoint: SemanticCheckpoint) throws -> ContentIndexDatabase.Revision {
        try database.commit(replacing: checkpoint.replacing, changes: checkpoint.forEach)
    }

    func size() throws -> Int64 { try database.size() }
    func remove() throws { try database.remove() }

    /// The v3 seal covers a single property list. Authenticate it all, then visit documents
    /// individually to avoid retaining a second array of every passage and vector.
    private struct Snapshot: DecodableWithConfiguration {
        private enum Keys: String, CodingKey { case version, revision, sentences, files }
        let library: SemanticLibrary

        init(from decoder: Decoder, configuration store: SemanticDocumentStore) throws {
            var result = SemanticLibrary(sentences: store.sentences)
            let fields = try decoder.container(keyedBy: Keys.self)
            guard try fields.decode(Int.self, forKey: .version) == 3,
                  try fields.decode(Int.self, forKey: .revision) == embeddings,
                  try fields.decode(Bool.self, forKey: .sentences) == store.sentences else {
                library = result
                return
            }
            var files = try fields.nestedUnkeyedContainer(forKey: .files)
            guard let count = files.count, count <= store.maxFiles else {
                library = result
                return
            }
            while !files.isAtEnd {
                try Task.checkCancellation()
                let file = try files.superDecoder()
                guard let document = try? StoredDocument(from: file, configuration: store.maxChunks),
                      let record = document.validated() else { continue }
                try result.restore(record, at: PathSpelling.short(document.path), id: nil)
            }
            library = result
        }
    }
}
