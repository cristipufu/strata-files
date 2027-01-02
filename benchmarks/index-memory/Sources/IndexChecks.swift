import Foundation
import IndexBenchMetrics
import StrataIndex

nonisolated struct IndexChecks {
    let tree: GeneratedTree
    let store: IndexStore
    let scopedFiles: IndexScopedFiles

    private var workload: Workload { tree.workload }
    private var revision: Int { workload.revision }

    private func check(_ path: String, files: Int, bytes: Int) throws {
        guard store.tryRead({ columns in
            guard let id = columns.lookup(path) else { return false }
            let size = columns.sizes[Int(id)]
            return size.files == files && size.bytes == bytes
                && columns.allocatedSize(id) == Int64(files) * 4096
        }) == true else { throw BenchError("Incorrect size, allocation or file count for \(path)") }
    }

    private func checkSizeTables() throws {
        let partitioned = store.read { columns in
            let totals = columns.sizes.totals
            let files = columns.sizes.files
            let folders = workload.mode == .compact ? workload.folderCount : columns.count
            let searchable = workload.mode == .compact ? workload.sourceCount : 0
            return totals.bytes.count == folders && totals.files.count == folders && totals.allocated.count == folders
                && files.bytes.count == searchable && files.allocated.count == searchable
        }
        guard partitioned else { throw BenchError("Incorrect number of folder totals or searchable file sizes") }
    }

    func folderSizes() throws -> UInt64 {
        try checkSizeTables()
        let generatedBytes = workload.scopedFiles * 100 + workload.changedFolders * workload.files * revision
        let sourceBytes = workload.projects * (31 + workload.sources * 23)
        try check(workload.root, files: workload.scopedFiles + workload.sourceCount, bytes: generatedBytes + sourceBytes)
        let paths = workload.changedPaths
        for path in paths {
            let group = (path as NSString).deletingLastPathComponent
            try check(group, files: workload.folders * workload.files, bytes: (workload.folders * 100 + revision) * workload.files)
        }
        var samples = [UInt64]()
        for i in 0..<2048 {
            let path = paths[i % paths.count]
            let begin = DispatchTime.now().uptimeNanoseconds
            try check(path, files: workload.files, bytes: (100 + revision) * workload.files)
            samples.append(DispatchTime.now().uptimeNanoseconds - begin)
        }
        return samples.sorted()[samples.count * 95 / 100]
    }

    func sourceSearch(inFirstProject: Bool) throws -> (elapsed: UInt64, cpu: UInt64) {
        let name = "source-0.swift"
        let first = workload.root + "/project-0"
        var query = IndexQuery.parse(name)
        if inFirstProject { query.scopePath = first }
        let start = try ProcessUsage(pid: getpid())
        let begin = DispatchTime.now().uptimeNanoseconds
        let result = IndexSearch.run(query, in: store, limit: 10, scopedFiles: scopedFiles)
        let elapsed = DispatchTime.now().uptimeNanoseconds - begin
        let end = try ProcessUsage(pid: getpid())
        guard end.cpuNanoseconds >= start.cpuNanoseconds else { throw BenchError("Search CPU counters decreased") }
        let projects = inFirstProject ? 1 : workload.projects
        let expected = Set((0..<projects).map { workload.root + "/project-\($0)/" + workload.sourceName(0, in: $0) })
        let found = Set(result.hits.map(\.path))
        guard result.total == projects, result.hits.count == min(10, projects), found.count == result.hits.count,
              found.isSubset(of: expected), result.hits.allSatisfy({ $0.size == 23 }) else {
            throw BenchError("Search returned the wrong source files")
        }
        return (elapsed, end.cpuNanoseconds - start.cpuNanoseconds)
    }

    func checkNoise() throws {
        guard IndexSearch.run(.parse("ext:bin"), in: store, limit: 1, scopedFiles: scopedFiles).total == 0 else {
            throw BenchError("Ordinary search exposed generated files")
        }
    }

    func explicitSearch() throws -> UInt64 {
        let folder = workload.root + "/project-0/target/unit-0"
        var query = IndexQuery.parse("ext:bin")
        query.scopePath = folder
        let before = tree.listings
        let begin = DispatchTime.now().uptimeNanoseconds
        let result = IndexSearch.run(query, in: store, limit: 10, scopedFiles: scopedFiles)
        let elapsed = DispatchTime.now().uptimeNanoseconds - begin
        guard tree.listings - before == (workload.mode == .compact ? 1 : 0),
              result.total == workload.files, result.hits.count == min(10, workload.files),
              result.hits.allSatisfy({ $0.path.hasPrefix(folder + "/artifact-\(revision)-") && $0.size == 100 + revision }) else {
            throw BenchError("Explicit search missed the current generated files")
        }
        return elapsed
    }
}
