#ifndef STRATA_INDEX_WRITE_TRACE_H
#define STRATA_INDEX_WRITE_TRACE_H

#include <stdint.h>

typedef struct {
    uint64_t database_bytes, journal_bytes, wal_bytes, other_bytes;
    uint64_t write_calls, sync_calls, truncate_calls, delete_calls;
} IndexWriteTotals;

typedef struct {
    uint64_t metadata, edits, base, fold, schema, rollback, unclassified;
} IndexTransactionTotals;

// Call once, before the benchmark starts any threads or opens a database.
int index_write_trace_install(void);
IndexWriteTotals index_write_trace_totals(void);
IndexTransactionTotals index_transaction_totals(void);
IndexTransactionTotals index_transaction_physical_totals(void);
uint64_t index_transaction_sampling_errors(void);

#endif
