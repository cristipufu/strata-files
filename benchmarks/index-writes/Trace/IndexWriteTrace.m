#include "CIndexWriteTrace.h"
#include "TransactionTrace.h"
#include <SQLCipher/sqlite3.h>
#include <stdatomic.h>
#include <string.h>

// The benchmark owns this process. Forward every operation to SQLCipher's selected VFS.
// Only successful writes and syncs count. The shipping app never links this target.
typedef enum { DATABASE, JOURNAL, WAL, OTHER, KIND_COUNT } FileKind;
typedef struct {
    sqlite3_file file;
    sqlite3_file *inner;
    FileKind kind;
    sqlite3_io_methods methods;
} TraceFile;

static sqlite3_vfs trace_vfs;
static _Atomic uint64_t bytes[KIND_COUNT], writes, syncs, truncates, deletes;

IndexWriteTotals index_write_trace_totals(void) {
    return (IndexWriteTotals){bytes[DATABASE], bytes[JOURNAL], bytes[WAL], bytes[OTHER], writes, syncs, truncates, deletes};
}

static sqlite3_file *inner(sqlite3_file *f) { return ((TraceFile *)f)->inner; }
static int close_file(sqlite3_file *f) {
    sqlite3_file *target = inner(f);
    int status = target->pMethods->xClose(target);
    sqlite3_free(target);
    f->pMethods = NULL;
    return status;
}
static int write_file(sqlite3_file *f, const void *buf, int n, sqlite3_int64 offset) {
    sqlite3_file *target = inner(f);
    int status = target->pMethods->xWrite(target, buf, n, offset);
    if (status == SQLITE_OK) {
        transaction_trace_wrote((uint64_t)n);
        atomic_fetch_add_explicit(&bytes[((TraceFile *)f)->kind], (uint64_t)n, memory_order_relaxed);
        atomic_fetch_add_explicit(&writes, 1, memory_order_relaxed);
    }
    return status;
}
static int sync_file(sqlite3_file *f, int flags) {
    sqlite3_file *target = inner(f);
    int status = target->pMethods->xSync(target, flags);
    if (status == SQLITE_OK) atomic_fetch_add_explicit(&syncs, 1, memory_order_relaxed);
    return status;
}
static int read_file(sqlite3_file *f, void *b, int n, sqlite3_int64 off) {
    return inner(f)->pMethods->xRead(inner(f), b, n, off);
}
static int truncate_file(sqlite3_file *f, sqlite3_int64 size) {
    int status = inner(f)->pMethods->xTruncate(inner(f), size);
    if (status == SQLITE_OK) atomic_fetch_add_explicit(&truncates, 1, memory_order_relaxed);
    return status;
}
static int file_size(sqlite3_file *f, sqlite3_int64 *size) { return inner(f)->pMethods->xFileSize(inner(f), size); }
static int lock_file(sqlite3_file *f, int level) { return inner(f)->pMethods->xLock(inner(f), level); }
static int unlock_file(sqlite3_file *f, int level) { return inner(f)->pMethods->xUnlock(inner(f), level); }
static int reserved(sqlite3_file *f, int *out) { return inner(f)->pMethods->xCheckReservedLock(inner(f), out); }
static int control(sqlite3_file *f, int op, void *arg) { return inner(f)->pMethods->xFileControl(inner(f), op, arg); }
static int sector_size(sqlite3_file *f) { return inner(f)->pMethods->xSectorSize(inner(f)); }
static int characteristics(sqlite3_file *f) { return inner(f)->pMethods->xDeviceCharacteristics(inner(f)); }
static int shm_map(sqlite3_file *f, int page, int size, int extend, void volatile **out) {
    return inner(f)->pMethods->xShmMap(inner(f), page, size, extend, out);
}
static int shm_lock(sqlite3_file *f, int offset, int count, int flags) {
    return inner(f)->pMethods->xShmLock(inner(f), offset, count, flags);
}
static void shm_barrier(sqlite3_file *f) { inner(f)->pMethods->xShmBarrier(inner(f)); }
static int shm_unmap(sqlite3_file *f, int remove) { return inner(f)->pMethods->xShmUnmap(inner(f), remove); }
static int fetch(sqlite3_file *f, sqlite3_int64 off, int n, void **out) { return inner(f)->pMethods->xFetch(inner(f), off, n, out); }
static int unfetch(sqlite3_file *f, sqlite3_int64 off, void *p) { return inner(f)->pMethods->xUnfetch(inner(f), off, p); }

static FileKind file_kind(int flags) {
    if (flags & SQLITE_OPEN_MAIN_DB) return DATABASE;
    if (flags & SQLITE_OPEN_MAIN_JOURNAL) return JOURNAL;
    if (flags & SQLITE_OPEN_WAL) return WAL;
    return OTHER;
}
static sqlite3_vfs *parent(sqlite3_vfs *v) { return v->pAppData; }
static int open_file(sqlite3_vfs *v, const char *path, sqlite3_file *f, int flags, int *out) {
    TraceFile *trace = (TraceFile *)f;
    trace->file.pMethods = NULL;
    sqlite3_file *target = sqlite3_malloc(parent(v)->szOsFile);
    if (!target) return SQLITE_NOMEM;
    memset(target, 0, (size_t)parent(v)->szOsFile);
    int result = parent(v)->xOpen(parent(v), path, target, flags, out);
    if (result != SQLITE_OK) {
        if (target->pMethods) target->pMethods->xClose(target);
        sqlite3_free(target);
        return result;
    }
    const sqlite3_io_methods *m = target->pMethods;
    trace->inner = target;
    trace->kind = file_kind(flags);
    trace->methods = (sqlite3_io_methods){
        .iVersion = m->iVersion < 3 ? m->iVersion : 3, .xClose = close_file, .xRead = read_file, .xWrite = write_file,
        .xTruncate = truncate_file, .xSync = sync_file, .xFileSize = file_size, .xLock = lock_file, .xUnlock = unlock_file,
        .xCheckReservedLock = reserved, .xFileControl = control, .xSectorSize = sector_size, .xDeviceCharacteristics = characteristics
    };
    if (m->iVersion >= 2 && m->xShmMap) {
        trace->methods.xShmMap = shm_map;
        trace->methods.xShmLock = shm_lock;
        trace->methods.xShmBarrier = shm_barrier;
        trace->methods.xShmUnmap = shm_unmap;
    }
    if (m->iVersion >= 3 && m->xFetch) {
        trace->methods.xFetch = fetch;
        trace->methods.xUnfetch = unfetch;
    }
    trace->file.pMethods = &trace->methods;
    return SQLITE_OK;
}
static int delete_file(sqlite3_vfs *v, const char *p, int sync) {
    int status = parent(v)->xDelete(parent(v), p, sync);
    if (status == SQLITE_OK) atomic_fetch_add_explicit(&deletes, 1, memory_order_relaxed);
    return status;
}
static int access_file(sqlite3_vfs *v, const char *p, int flags, int *out) { return parent(v)->xAccess(parent(v), p, flags, out); }
static int full_path(sqlite3_vfs *v, const char *p, int n, char *out) { return parent(v)->xFullPathname(parent(v), p, n, out); }
static void *dl_open(sqlite3_vfs *v, const char *p) { return parent(v)->xDlOpen(parent(v), p); }
static void dl_error(sqlite3_vfs *v, int n, char *p) { parent(v)->xDlError(parent(v), n, p); }
static void (*dl_sym(sqlite3_vfs *v, void *h, const char *s))(void) { return parent(v)->xDlSym(parent(v), h, s); }
static void dl_close(sqlite3_vfs *v, void *h) { parent(v)->xDlClose(parent(v), h); }
static int randomness(sqlite3_vfs *v, int n, char *p) { return parent(v)->xRandomness(parent(v), n, p); }
static int sleep_vfs(sqlite3_vfs *v, int us) { return parent(v)->xSleep(parent(v), us); }
static int current_time(sqlite3_vfs *v, double *out) { return parent(v)->xCurrentTime(parent(v), out); }
static int last_error(sqlite3_vfs *v, int n, char *out) { return parent(v)->xGetLastError(parent(v), n, out); }
static int time64(sqlite3_vfs *v, sqlite3_int64 *out) { return parent(v)->xCurrentTimeInt64(parent(v), out); }
static int set_call(sqlite3_vfs *v, const char *p, sqlite3_syscall_ptr fn) { return parent(v)->xSetSystemCall(parent(v), p, fn); }
static sqlite3_syscall_ptr get_call(sqlite3_vfs *v, const char *p) { return parent(v)->xGetSystemCall(parent(v), p); }
static const char *next_call(sqlite3_vfs *v, const char *p) { return parent(v)->xNextSystemCall(parent(v), p); }

int index_write_trace_install(void) {
    sqlite3_vfs *v = sqlite3_vfs_find(NULL);
    if (!v || v == &trace_vfs) return SQLITE_MISUSE;
    trace_vfs = (sqlite3_vfs){
        .iVersion = v->iVersion < 3 ? v->iVersion : 3, .szOsFile = sizeof(TraceFile), .mxPathname = v->mxPathname,
        .zName = "strata-benchmark", .pAppData = v, .xOpen = open_file, .xDelete = delete_file, .xAccess = access_file,
        .xFullPathname = full_path, .xDlOpen = v->xDlOpen ? dl_open : NULL, .xDlError = v->xDlError ? dl_error : NULL,
        .xDlSym = v->xDlSym ? dl_sym : NULL, .xDlClose = v->xDlClose ? dl_close : NULL, .xRandomness = randomness,
        .xSleep = sleep_vfs, .xCurrentTime = current_time, .xGetLastError = v->xGetLastError ? last_error : NULL,
        .xCurrentTimeInt64 = v->iVersion >= 2 && v->xCurrentTimeInt64 ? time64 : NULL,
        .xSetSystemCall = v->iVersion >= 3 && v->xSetSystemCall ? set_call : NULL,
        .xGetSystemCall = v->iVersion >= 3 && v->xGetSystemCall ? get_call : NULL,
        .xNextSystemCall = v->iVersion >= 3 && v->xNextSystemCall ? next_call : NULL
    };
    int status = transaction_trace_install();
    return status == SQLITE_OK ? sqlite3_vfs_register(&trace_vfs, 1) : status;
}
