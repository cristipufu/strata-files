# Index write benchmark

Run this on an Apple silicon Mac with the same Xcode toolchain as Strata and Python 3.9 or later.

```sh
python3 benchmarks/index-writes/run.py --output build/index-baseline.json
python3 benchmarks/index-writes/report.py build/index-baseline.json --top 10
python3 benchmarks/index-writes/report.py build/index-baseline.json --check
```

The default run checks the write budget over **960 mixed checkpoints across eight repositories**, then profiles each operation separately. A budget or accounting violation produces a complete JSON report and exit status 2. Compare two reports even when the baseline failed. For a shorter diagnostic run, pass `--operations-only`.

The runner builds optimized helpers through the repository’s Swift package so it can use the production index worker, scanner, persistence code and pinned SQLCipher. Its SwiftPM workspace is `.build/benchmarks/index-writes/`, so it can build alongside app development. CI supplies the helpers from its optimized build. Each trial gets a private temporary directory and a disposable encryption key. The writer edits real files there. The indexer runs in another process. Setup, building and creating the starting index finish before the first measurement. Reports use new paths and the runner removes its fixtures on exit.

## Investigate an outlier

1. **Start with the controls.** `idle` asks the worker to flush with no event. `unchanged-event` delivers a directory notification after zero changes. `content-only` changes the file’s bytes while preserving its name, size, identity and modification time. The `cursor-only` calibration explicitly persists a new event cursor with zero changed file entries using the same encryption and durability settings. It measures the fixed cost of that kind of commit on this machine.
2. **Rank the operations.** Each trial exercises one of create, same-size overwrite, append, atomic editor save, timestamp change, rename, cross-folder move, delete or move of a populated folder into and out of the index. The table shows median results across trials, including final cleanup. Compare cost per requested operation and per changed item. Check the first and last quarter of the trial for increasing cost. A single folder rename can change hundreds of paths.
3. **Inspect an expensive save.** The report lists checkpoints with the largest excess over their operation’s median. Reproduce one with the same settings and `--explain-step N`. A separate helper reads consistent encrypted snapshots from immediately before and after that save. It reports distinct entry IDs with changed column values, exact differing bytes, and touched 16 KiB regions. It also compares main-file page images and uses SQLCipher’s `dbstat` table to identify the table or index owning each changed page at either endpoint. Pages without a B-tree owner are labeled explicitly. Multiple writes to the same page can leave one changed image. The VFS totals include every successful write.
4. **Change one variable.** Keep the operation and machine fixed. Vary operations per checkpoint (`--batch`), unchanged entries (`--surrounding`), bytes per write (`--file-bytes`), children per moved directory (`--tree-files`), or duration (`--rounds`). Long runs exercise ongoing cleanup. A 960-checkpoint run can expose costs the first 16 or 240 saves miss.
5. **Compare revisions.** Run the same command against both revisions, using different output paths. The comparison rejects mismatched workloads. It ranks regressions and shows the changes in database, rollback journal and final cleanup writes. Check the raw repetitions when a difference is small. Run the existing sustained crash/restart gate and a matched live-app comparison before making a release claim.

```sh
python3 benchmarks/index-writes/run.py --operations rename atomic-save tree-move \
  --rounds 32 --batch 8 --trials 3 --surrounding 120000 --explain-step 8 \
  --output build/index-before.json

# Repeat on the candidate with the same flags and --output build/index-after.json.
python3 benchmarks/index-writes/report.py build/index-before.json build/index-after.json
```

For a storage experiment, change one database structure in a separate worktree. For example, to measure the cost of the pending-edit lookup index, build the candidate with just the `CREATE INDEX edits_by_block` statement omitted from `IndexDeltaLog.create()`. Run the following in both worktrees with different report paths. Each creates a new database with that revision’s schema. Compare checkpoint 800, the mixed workload, final cleanup, CPU and recovery before drawing a conclusion about that index. Existing installations also need an independently tested migration for a schema change.

```sh
python3 benchmarks/index-writes/run.py --operations atomic-save --rounds 960 --batch 4 \
  --trials 1 --explain-step 800 --output build/index-lookup-experiment.json
```

## What makes a run pass

- For every checkpoint and the final cleanup, SQLCipher bytes by file must equal bytes by transaction purpose. A benchmark-only SQL trace groups writes when a transaction finishes. Edits and their durable checkpoint share one commit. Base updates, metadata-only commits and cleanup have separate categories. New SQL mutation forms are unclassified until reviewed.
- macOS process bytes are sampled at the beginning and end of each transaction. The attributed intervals must sum to the checkpoint total. Checkpoints plus final cleanup must sum to the full trial. The report flags any residual, unknown SQL, unexpected file kind, rollback or schema creation in a warm run. Idle, unchanged events and content-only overwrites must produce zero physical and SQLCipher writes.
- [budgets.json](budgets.json) sets limits on median physical and SQLCipher writes per scenario in the standard fixture, plus a physical ceiling on **every individual checkpoint**. The limits use three 0.8.13 trials, with the largest observed trial total including cleanup rounded up to 128 KiB for physical writes and 64 KiB for submitted bytes. Individual checkpoint ceilings round up to 32 KiB. Tighter limits can accompany an improvement that survives a matched rerun and crash recovery. Changing workload dimensions explicitly disables those size-specific ceilings. Accounting and zero-write controls still apply.
- To compare a different workload against a saved reference, run `python3 benchmarks/index-writes/report.py before.json after.json --max-regression-percent 0`. It checks total physical writes, late-run cost, p95 and the worst checkpoint for each operation. Supply a measured noise allowance for the same host if needed. A failing candidate budget or accounting check also fails this comparison.

## Reproduce the sustained write limit

```sh
python3 benchmarks/index-writes/sustained.py --rounds 240
python3 benchmarks/index-writes/sustained.py --rounds 960
```

These commands run just the mixed workload. Each checkpoint changes generated files, downloads and source files in eight repositories surrounded by 120,000 index entries. Operations and payload sizes follow the release fixture’s fixed sequence. The filesystem supplies inode identities and modification times. Every checkpoint has separate writer, indexer and transaction counters. The writer folds pending edits into the base index, measures that cleanup, then exits during an open encrypted transaction. A new process verifies the last committed names, sizes, entry IDs and cursor, then replays the remaining change. The overall run fails if the indexer averages 384 KiB or more of physical writes or 320 KiB or more of logical writes per checkpoint, or if its accounting fails. The tagged 0.8.13 release suite used 240 checkpoints.

## What the numbers mean

| Measurement | Source and unit |
|---|---|
| Operations and changes | One user operation per chosen file or directory. Before/after path, inode, birth time, size, timestamp and, for same-size rewrites, content digest identify what changed. The JSON records change types, distinct paths and identities across the trial, and paths entering or leaving the indexed scope. |
| Payload | Actual content bytes submitted by the writer. Moving, deleting or touching a file has zero payload. An atomic editor save writes a temporary file and replaces the destination. |
| Writer and index physical writes | macOS `proc_pid_rusage(RUSAGE_INFO_V4)` for the two processes. The ratio is omitted when macOS charges the writer zero bytes. Filesystem metadata can be charged elsewhere. Device-wide and SSD-internal writes have different accounting. |
| Database, rollback journal and WAL | A benchmark-only VFS counts successful SQLCipher file writes by file kind. The JSON also includes write, sync, truncate and delete call counts. Submitted bytes and physical process writes are separate measurements of the same work. |
| Per-checkpoint vs. final cleanup | Each checkpoint records the writer, indexer and SQLCipher counters separately. The runner forces all pending edits into the base at the end and includes this work once in the total. The p95 and individual outliers describe foreground checkpoint work. The fold column shows the separate final cleanup. |
| CPU and time | The JSON includes user plus system CPU in nanoseconds for each process, and elapsed time per index request. Use a matching machine, sync policy and diagnostic setting for comparisons. |

The per-operation profile attributes writes to a controlled checkpoint and the transactions inside it. Changes to several entries and the event cursor can share pages and a single durable commit. The process counter says when macOS charged the bytes. It cannot identify an SSD sector or assign shared writes to one field. Use `--batch 1` to isolate a single action. Use larger batches and more checkpoints to expose interactions between actions. The live application runs additional services outside this benchmark.

The page comparison identifies the lock-byte page and uses auto-vacuum and freelist state to distinguish pointer-map and free pages when the assignment is unambiguous. [SQLite database file format](https://sqlite.org/fileformat2.html)

By default each checkpoint contains four operations, and each scenario runs 16 checkpoints in three independent trials. Strata normally batches saves for up to a minute. Here the driver supplies the affected directories and explicitly flushes the real worker, which makes the batch size and order reproducible. Source writes use fsync on the file and, for namespace changes, on the affected directories. Use `--sync buffered` to measure a buffered writer. Names and timestamps are deterministic. Filesystem identities come from the actual fixture. The repeated directory moves preserve descendant identities.

A fresh process verifies names, file sizes, indexed timestamps, search results and the durable cursor both before and after final cleanup. An unchanged index may legitimately retain its earlier cursor. For explicitly built helpers, supply `--binary` and `--sustained-binary` from the same build. The report records the helper hashes, hardware model, macOS version, checkout revision and dirty state. With `--explain-step`, the snapshot reader requires a published standalone rollback-mode database. It refuses to copy an active recovery sidecar.

Run the toolkit’s fast checks with `python3 -m unittest discover -s benchmarks/index-writes -p 'test_*.py'`.
