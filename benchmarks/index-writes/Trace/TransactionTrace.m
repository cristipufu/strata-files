#include "TransactionTrace.h"
#include <SQLCipher/sqlite3.h>
#include <libproc.h>
#include <stdatomic.h>
#include <string.h>
#include <unistd.h>

// Each IndexDatabase transaction is synchronous on one thread. Attribute the entire commit,
// including its rollback journal, after all participating statements are known.
enum Mutation { METADATA = 1, EDIT = 2, RETIRE = 4, BASE = 8, BUDGET = 16, SCHEMA = 32, UNKNOWN = 64 };
enum Kind { METADATA_ONLY, EDIT_CHECKPOINT, BASE_CHECKPOINT, FOLD, SETUP, ROLLBACK, UNCLASSIFIED, COUNT };
static _Atomic uint64_t totals[COUNT], physical[COUNT], sampling_errors;
static _Thread_local struct {
    sqlite3 *owner;
    unsigned mutations;
    uint64_t bytes;
    uint64_t start_physical;
} transaction;

IndexTransactionTotals index_transaction_totals(void) {
    return (IndexTransactionTotals){totals[METADATA_ONLY], totals[EDIT_CHECKPOINT], totals[BASE_CHECKPOINT],
                                   totals[FOLD], totals[SETUP], totals[ROLLBACK], totals[UNCLASSIFIED]};
}

IndexTransactionTotals index_transaction_physical_totals(void) {
    return (IndexTransactionTotals){physical[METADATA_ONLY], physical[EDIT_CHECKPOINT], physical[BASE_CHECKPOINT],
                                   physical[FOLD], physical[SETUP], physical[ROLLBACK], physical[UNCLASSIFIED]};
}

uint64_t index_transaction_sampling_errors(void) { return sampling_errors; }

static uint64_t process_writes(void) {
    struct rusage_info_v4 usage = {0};
    if (proc_pid_rusage(getpid(), RUSAGE_INFO_V4, (rusage_info_t *)&usage) == 0) return usage.ri_diskio_byteswritten;
    atomic_fetch_add_explicit(&sampling_errors, 1, memory_order_relaxed);
    return 0;
}

void transaction_trace_wrote(uint64_t bytes) {
    if (transaction.owner) transaction.bytes += bytes;
    else atomic_fetch_add_explicit(&totals[UNCLASSIFIED], bytes, memory_order_relaxed);
}

static void finish(enum Kind kind) {
    uint64_t end = process_writes();
    if (end >= transaction.start_physical) {
        atomic_fetch_add_explicit(&physical[kind], end - transaction.start_physical, memory_order_relaxed);
    } else {
        atomic_fetch_add_explicit(&sampling_errors, 1, memory_order_relaxed);
    }
    atomic_fetch_add_explicit(&totals[kind], transaction.bytes, memory_order_relaxed);
    memset(&transaction, 0, sizeof(transaction));
}

static enum Kind purpose(unsigned mutations) {
    if (mutations & UNKNOWN) return UNCLASSIFIED;
    if (mutations & SCHEMA) return SETUP;
    if (mutations & METADATA) {
        if (mutations & BASE) return BASE_CHECKPOINT;
        if (mutations & EDIT) return EDIT_CHECKPOINT;
        if (mutations == METADATA) return METADATA_ONLY;
    }
    if ((mutations & (BASE | RETIRE)) == (BASE | RETIRE)) return FOLD;
    return UNCLASSIFIED;
}

static int starts(const char *sql, const char *prefix) {
    size_t n = strlen(prefix);
    if (sqlite3_strnicmp(sql, prefix, (int)n) != 0) return 0;
    char boundary = sql[n];
    return !boundary || boundary == ' ' || boundary == '(' || boundary == ';';
}

// Match the table actually targeted by Strata's write statements. A new form is a reviewable
// unknown. Do not assign bytes to individual tables sharing a commit.
static unsigned mutation(const char *sql) {
    if (starts(sql, "CREATE TABLE") || starts(sql, "CREATE INDEX") || starts(sql, "DROP INDEX edits_by_block")) return SCHEMA;
    if (starts(sql, "INSERT OR REPLACE INTO metadata")) return METADATA;
    if (starts(sql, "INSERT INTO edits") || starts(sql, "UPDATE edits")) return EDIT;
    if (starts(sql, "DELETE FROM edits")) return RETIRE;
    if (starts(sql, "INSERT INTO blocks") || starts(sql, "INSERT OR REPLACE INTO blocks") || starts(sql, "DELETE FROM blocks")) return BASE;
    if (starts(sql, "UPDATE edit_budget") || starts(sql, "INSERT INTO edit_budget")) return BUDGET;
    return UNKNOWN;
}

static int trace(unsigned event, void *context, void *object, void *detail) {
    (void)detail;
    sqlite3 *db = context;
    if (event == SQLITE_TRACE_CLOSE) {
        if (transaction.owner == db) finish(UNCLASSIFIED);
        return 0;
    }
    sqlite3_stmt *statement = object;
    const char *sql = sqlite3_sql(statement);
    if (!sql) return 0;
    if (event == SQLITE_TRACE_STMT && starts(sql, "BEGIN")) {
        if (transaction.owner) finish(UNCLASSIFIED);
        transaction.owner = db;
        transaction.start_physical = process_writes();
    } else if (transaction.owner == db) {
        if (starts(sql, "COMMIT") || starts(sql, "ROLLBACK")) {
            if (event == SQLITE_TRACE_PROFILE && sqlite3_get_autocommit(db)) {
                finish(starts(sql, "ROLLBACK") ? ROLLBACK : purpose(transaction.mutations));
            }
        } else if (event == SQLITE_TRACE_STMT && !sqlite3_stmt_readonly(statement)) {
            transaction.mutations |= mutation(sql);
        }
    } else if (transaction.owner && event == SQLITE_TRACE_STMT) {
        // An interleaved connection invalidates this thread's attribution.
        transaction.mutations |= UNKNOWN;
    }
    return 0;
}

static int attach(sqlite3 *db, char **error, const sqlite3_api_routines *api) {
    (void)error;
    (void)api;
    return sqlite3_trace_v2(db, SQLITE_TRACE_STMT | SQLITE_TRACE_PROFILE | SQLITE_TRACE_CLOSE, trace, db);
}

int transaction_trace_install(void) {
    return sqlite3_auto_extension((void (*)(void))attach);
}
