import CIndexWriteTrace
import Darwin
import Foundation

package struct BenchError: Error, CustomStringConvertible {
    package let description: String
    package init(_ message: String) { description = message }
}

struct ProcessUsage: Codable {
    let physicalBytes, logicalBytes, cpuNanoseconds: UInt64

    init(pid: pid_t) throws {
        var info = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        guard status == 0 else { throw BenchError("Could not read process counters for PID \(pid)") }
        var scale = mach_timebase_info_data_t()
        guard mach_timebase_info(&scale) == KERN_SUCCESS, scale.denom > 0 else { throw BenchError("Unavailable Mach timebase") }
        physicalBytes = info.ri_diskio_byteswritten
        logicalBytes = info.ri_logical_writes
        let ticks = info.ri_user_time + info.ri_system_time
        cpuNanoseconds = UInt64(Double(ticks) * Double(scale.numer) / Double(scale.denom))
    }
}

struct DatabaseWrites: Codable {
    let databaseBytes, journalBytes, walBytes, otherBytes, writeCalls, syncCalls, truncateCalls, deleteCalls: UInt64

    init() {
        let totals = index_write_trace_totals()
        databaseBytes = totals.database_bytes
        journalBytes = totals.journal_bytes
        walBytes = totals.wal_bytes
        otherBytes = totals.other_bytes
        writeCalls = totals.write_calls
        syncCalls = totals.sync_calls
        truncateCalls = totals.truncate_calls
        deleteCalls = totals.delete_calls
    }
}

struct TransactionWrites: Codable {
    let metadataBytes, editCheckpointBytes, baseCheckpointBytes, foldBytes, schemaBytes, rollbackBytes, unclassifiedBytes: UInt64

    init(_ transactions: IndexTransactionTotals) {
        metadataBytes = transactions.metadata
        editCheckpointBytes = transactions.edits
        baseCheckpointBytes = transactions.base
        foldBytes = transactions.fold
        schemaBytes = transactions.schema
        rollbackBytes = transactions.rollback
        unclassifiedBytes = transactions.unclassified
    }
}

package struct IndexWriteCounters: Codable {
    package static func installTrace() throws {
        guard index_write_trace_install() == 0 else { throw BenchError("Unavailable SQLCipher VFS") }
    }

    package static var tracedDatabaseBytes: UInt64 { index_write_trace_totals().database_bytes }

    let writer: ProcessUsage
    let index: ProcessUsage
    let sqlite: DatabaseWrites
    let sqlTransactions: TransactionWrites
    let physicalDuringTransactions: TransactionWrites

    package init(writerPID: pid_t) throws {
        writer = try ProcessUsage(pid: writerPID)
        index = try ProcessUsage(pid: getpid())
        sqlite = DatabaseWrites()
        guard index_transaction_sampling_errors() == 0 else { throw BenchError("Failed to sample a transaction's process write counters") }
        sqlTransactions = TransactionWrites(index_transaction_totals())
        physicalDuringTransactions = TransactionWrites(index_transaction_physical_totals())
    }
}
