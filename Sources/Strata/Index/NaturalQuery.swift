import Foundation
import os

/// Plain-English searches ("pdfs from last week bigger than 10mb") become index filters. Explicit syntax
/// (`ext:`, `size:`, …) always wins; plain name searches ("invoice") are left alone.
package nonisolated struct NaturalQuery {
    package let syntax: IndexQuery
    let interpretation: (query: IndexQuery, filter: SearchFilter)?

    package init(_ text: String) {
        syntax = IndexQuery.parse(text)
        interpretation = Self.interpret(text, syntax: syntax)
    }

    package var filtersBySize: Bool {
        let query = interpretation?.query ?? syntax
        return query.minSize != nil || query.maxSize != nil
    }

    package static func interpret(_ text: String) -> (query: IndexQuery, filter: SearchFilter)? {
        Self(text).interpretation
    }

    private static func interpret(_ text: String, syntax: IndexQuery) -> (query: IndexQuery, filter: SearchFilter)? {
        guard syntax.extensions.isEmpty, syntax.kind == nil, syntax.minSize == nil, syntax.maxSize == nil,
              syntax.modifiedAfter == nil, syntax.modifiedBefore == nil, syntax.scopePath == nil,
              syntax.scopeNames.isEmpty, syntax.pathTerms.isEmpty, syntax.excludedTerms.isEmpty,
              syntax.regex == nil, !syntax.invalidRegex, !syntax.caseSensitive else { return nil }
        let filter = QueryInterpreter.parse(text).filter
        guard !filter.kinds.isEmpty || !filter.extensions.isEmpty || filter.minSize != nil || filter.maxSize != nil
                || filter.modifiedAfter != nil || filter.modifiedBefore != nil else { return nil }

        var query = IndexQuery()
        query.terms = (filter.nameContains + filter.keywords).map { Array($0.lowercased().utf8) }
        var extensions = Set(filter.extensions.map { $0.lowercased() })
        for kind in filter.kinds {
            switch kind {
            case .folder: query.kind = .folder
            case .application: query.kind = .app
            case .pdf: extensions.insert("pdf")
            case .book: extensions.formUnion(IndexSearch.extensions(for: .book))
            case .comic: extensions.formUnion(IndexSearch.extensions(for: .comic))
            case .image: extensions.formUnion(IndexSearch.extensions(for: .image))
            case .movie: extensions.formUnion(IndexSearch.extensions(for: .video))
            case .audio: extensions.formUnion(IndexSearch.extensions(for: .audio))
            case .archive: extensions.formUnion(IndexSearch.extensions(for: .archive))
            case .code: extensions.formUnion(IndexSearch.extensions(for: .code))
            case .document: extensions.formUnion(IndexSearch.extensions(for: .document))
            case .text: extensions.formUnion(["txt", "md", "markdown", "rtf", "log"])
            case .spreadsheet: extensions.formUnion(["xls", "xlsx", "numbers", "csv", "ods", "tsv"])
            case .presentation: extensions.formUnion(["key", "ppt", "pptx", "odp"])
            case .diskImage: extensions.formUnion(["dmg", "iso", "img", "sparseimage"])
            }
        }
        // A folder kind can't be combined with file extensions; extensions mean files.
        if !extensions.isEmpty, query.kind == .folder { query.kind = nil }
        query.extensions = extensions
        query.minSize = filter.minSize
        query.maxSize = filter.maxSize
        query.modifiedAfter = filter.modifiedAfter.map(indexStamp)
        query.modifiedBefore = filter.modifiedBefore.map(indexStamp)
        let mentioned = (filter.nameContains + filter.keywords).map { $0.lowercased() }
        query.includeHidden = mentioned.contains { $0.hasPrefix(".") }
        return (query, filter)
    }
}

extension IndexSearch {
    /// Where a search looks: a store, the folder in it to search (nil: all of it), and how many levels below the
    /// searched folder the store's root sits. Scores count depth, so the offset lines results from different stores up.
    package nonisolated struct Source: Sendable {
        package let store: IndexStore
        package let scopePath: String?
        package let depth: Int
        /// Keeps this source's results per query (the index's part of a folder search doesn't change while the folder
        /// is read, so it isn't searched again on every refresh).
        package var cache: ResultCache? = nil
        package var scopedFiles: IndexScopedFiles? = nil

        var isInvalidated: Bool { scopedFiles?.isInvalidated() ?? false }
    }

    /// Results by query, for a source that doesn't change while it's searched repeatedly.
    package nonisolated final class ResultCache: @unchecked Sendable {
        private let lock = NSLock()
        private var results: [String: (hits: [IndexHit], total: Int)] = [:]

        package func value(_ key: String, isCancelled: @Sendable () -> Bool, _ make: () -> (hits: [IndexHit], total: Int)) -> (hits: [IndexHit], total: Int) {
            if let cached = lock.withLock({ results[key] }) { return cached }
            let made = make()
            guard !isCancelled() else { return ([], 0) }
            lock.withLock {
                if results.count > 64 { results.removeAll() }
                results[key] = made
            }
            return made
        }
    }

    /// A search as typed: plain English when it reads as such (name matches first, then what the reading found), the
    /// search syntax otherwise. The index and folder searches (`FolderSearch`) both run it, over their own stores.
    package static func understand(_ text: String, scopePath: String?, in store: IndexStore,
                                   limit: Int, scopedFiles: IndexScopedFiles? = nil) async
        -> (hits: [IndexHit], total: Int, interpretation: SearchFilter?) {
        await understand(text, sources: [Source(store: store, scopePath: scopePath, depth: 0, scopedFiles: scopedFiles)], limit: limit)
    }

    /// `understand` over several stores at once, merged by score: a folder search reads the parts of a folder the
    /// index doesn't have and takes the rest from the index.
    @concurrent
    package static func understand(_ text: String, sources: [Source],
                           limit: Int) async -> (hits: [IndexHit], total: Int, interpretation: SearchFilter?) {
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        return await withTaskCancellationHandler {
            understand(text, sources: sources, limit: limit, isCancelled: { cancelled.withLock { $0 } })
        } onCancel: { cancelled.withLock { $0 = true } }
    }

    nonisolated private static func understand(_ text: String, sources: [Source], limit: Int,
                                   isCancelled: @escaping @Sendable () -> Bool) -> (hits: [IndexHit], total: Int, interpretation: SearchFilter?) {
        guard !isCancelled() else { return ([], 0, nil) }
        func runAll(_ query: IndexQuery, limit: Int, tag: String) -> (hits: [IndexHit], total: Int) {
            let limit = max(0, limit)
            var hits: [IndexHit] = []
            var total = 0
            for (index, source) in sources.enumerated() {
                guard !isCancelled() else { return ([], 0) }
                guard !source.isInvalidated else { continue }
                var scoped = query
                if let root = source.scopePath {
                    if source.depth > 0, let path = query.scopePath {
                        // Compare the same spelling even if the request uses the kernel's /private prefix.
                        let asked = PathSpelling.short(path), indexed = PathSpelling.short(root)
                        if asked == indexed || asked.hasPrefix(indexed + "/") {
                            scoped.scopePath = asked
                        } else if indexed.hasPrefix(asked == "/" ? "/" : asked + "/") {
                            scoped.scopePath = root
                        } else {
                            continue
                        }
                    } else {
                        scoped.scopePath = root
                    }
                }
                let search = {
                    run(scoped, in: source.store, limit: limit, scopedFiles: source.scopedFiles, isCancelled: isCancelled)
                }
                let result = source.cache?.value("\(tag)|\(index)|\(limit)|\(text)", isCancelled: isCancelled, search) ?? search()
                guard !source.isInvalidated else { continue }
                total += result.total
                hits += source.depth == 0 ? result.hits : result.hits.map { $0.scored($0.score - 2 * source.depth) }
            }
            guard sources.count > 1 else { return (hits, total) }
            hits.sort { $0.score != $1.score ? $0.score > $1.score : $0.path < $1.path }
            return (Array(hits.prefix(limit)), total)
        }
        let input = NaturalQuery(text)
        let plain = input.syntax
        guard let interpreted = input.interpretation else {
            guard !plain.isEmpty else { return ([], 0, nil) }
            let result = runAll(plain, limit: limit, tag: "syntax")
            return (result.hits, result.total, nil)
        }
        // The words may also be a name ("Code", "Pictures", "notes.txt"): those matches come first, then what the
        // plain-English reading found.
        let named: (hits: [IndexHit], total: Int) = plain.isEmpty ? ([], 0) : runAll(plain, limit: 50, tag: "named")
        let result = runAll(interpreted.query, limit: limit, tag: "reading")
        let namedPaths = Set(named.hits.map(\.path))
        let rest = result.hits.filter { !namedPaths.contains($0.path) }
        return (named.hits + rest, named.hits.count + result.total - (result.hits.count - rest.count), interpreted.filter)
    }
}
