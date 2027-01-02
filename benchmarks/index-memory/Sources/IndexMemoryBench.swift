import Darwin
import Foundation
import IndexBenchMetrics
import StrataIndex
import Synchronization

nonisolated struct Measurement: Encodable {
    let records, deleted, nameBytes, storeBytes, listings: Int
    let footprintBytes, peakBytes, cpuNanoseconds, wallNanoseconds, physicalWrites: UInt64
    let lookupP95Nanoseconds, searchNanoseconds, searchCpuNanoseconds: UInt64
    let projectSearchNanoseconds, projectSearchCpuNanoseconds, scopedSearchNanoseconds: UInt64
}

@main
nonisolated struct IndexMemoryBench {
    static func main() async {
        do {
            guard let input = try FileHandle.standardInput.readToEnd() else { throw BenchError("Missing benchmark request") }
            let workload = try JSONDecoder().decode(Workload.self, from: input)
            let result = try await measure(workload)
            try FileHandle.standardOutput.write(contentsOf: JSONEncoder().encode(result))
        } catch {
            try? FileHandle.standardError.write(contentsOf: Data("Index memory benchmark failed. \(error)\n".utf8))
            exit(1)
        }
    }

    private static func measure(_ workload: Workload) async throws -> Measurement {
        let config = try workload.configuration()
        let tree = GeneratedTree(workload)
        let current = Mutex<IndexStore?>(nil)
        let worker = IndexWorker(watchesChanges: false, saveInterval: .infinity,
                                 fileDetail: workload.mode == .compact ? .searchableFiles : .allFiles,
                                 now: { tree.tick }, readDirectory: tree.read, readItem: { _, _, _ in ENOTSUP },
                                 readScannedDirectory: tree.read, journal: { _ in ["fixture"] }, mountedVolumes: { _ in [] },
                                 schedule: { _, _ in })
        defer { withExtendedLifetime(worker) {} }
        worker.onStore = { store in current.withLock { $0 = store } }
        let start = try ProcessUsage(pid: getpid())
        let begin = DispatchTime.now().uptimeNanoseconds
        await withCheckedContinuation { done in worker.start(config, importingPreviousIndex: false) { done.resume() } }
        guard tree.listings == (workload.phase == .build ? workload.folderCount : 0) else {
            throw BenchError("Unexpected startup reads. A saved index may have been rebuilt.")
        }
        try await IndexMaintenance(worker: worker, tree: tree).run()
        let elapsed = DispatchTime.now().uptimeNanoseconds - begin
        let end = try ProcessUsage(pid: getpid())
        try tree.finishMeasurement()
        guard let store = current.withLock({ $0 }), end.cpuNanoseconds >= start.cpuNanoseconds,
              end.physicalBytes >= start.physicalBytes else { throw BenchError("Missing store or invalid process counters") }
        var info = stat()
        guard lstat(config.file.path, &info) == 0, info.st_size > 0 else { throw BenchError("Checkpoint missing") }
        let footprint = try ProcessUsage.footprintBytes(pid: getpid())
        let peak = try ProcessUsage.peakBytes(pid: getpid())
        let checks = IndexChecks(tree: tree, store: store, scopedFiles: worker.scopedFiles())
        let readings = tree.listings
        let latency = try checks.folderSizes()
        let search = try checks.sourceSearch(inFirstProject: false)
        let project = try checks.sourceSearch(inFirstProject: true)
        try checks.checkNoise()
        guard tree.listings == readings else { throw BenchError("A size lookup or ordinary search read a directory") }
        let scopedSearch = try checks.explicitSearch()
        let counts = store.read { (rows: $0.count, deleted: $0.deletedCount(), names: $0.names.count) }
        return Measurement(records: counts.rows, deleted: counts.deleted, nameBytes: counts.names,
                           storeBytes: Int(info.st_size), listings: readings,
                           footprintBytes: footprint, peakBytes: peak, cpuNanoseconds: end.cpuNanoseconds - start.cpuNanoseconds,
                           wallNanoseconds: elapsed, physicalWrites: end.physicalBytes - start.physicalBytes,
                           lookupP95Nanoseconds: latency, searchNanoseconds: search.elapsed, searchCpuNanoseconds: search.cpu,
                           projectSearchNanoseconds: project.elapsed, projectSearchCpuNanoseconds: project.cpu,
                           scopedSearchNanoseconds: scopedSearch)
    }
}
