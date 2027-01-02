# File index memory and folder sizes

Run on macOS with the same Xcode toolchain as Strata Files.

```sh
python3 benchmarks/index-memory/run.py --output build/index-memory.json
```

The runner builds the optimized StrataIndexMemoryBench executable in `.build/benchmarks/index-memory`.
Pass `--binary` to use an existing build. Each phase has a ten-minute timeout.
The default is three paired trials with alternating order. Each trial compares the same worker keeping
every file against the app's policy of keeping folder totals in trees omitted from ordinary search. Each mode gets a fresh
private temporary directory and a random encryption key. The runner sends the key through standard input
and removes the fixture when the trial ends. Report paths must be new.

## Workload

Sixteen projects each contain Cargo.toml, 256 Swift files, and three generated trees named
`node_modules`, `.cache` and `target`. Each tree has 24 directories with 512 generated files apiece.
That gives 589,824 generated files, 4,112 ordinary files and 1,217 directories. A reader generates
one directory listing at a time. A byte per directory tracks which folders each round read so a
duplicate visit cannot hide a missing one. Both modes use Strata's scanner, event coalescing, refreshes,
search and SQLCipher persistence. The fixture isolates index work from creating physical files,
kernel event delivery, the UI and content search. Real filesystem tests cover those file operations
and failure paths separately.

Each phase runs in a new process. For compact storage the helper checks that the folder table has
one total per directory and the file size table has one row per searchable file, including after conversion.

1. **Build** scans the tree and saves the encrypted index.
2. **Reopen** loads the checkpoint with zero directory listings.
3. **Churn** loads the checkpoint and replaces the same 24,576 generated files three times. Each
   round sends four events per affected folder and requires exactly one read per affected directory.
   The worker can hold up to 256 trees for the quiet interval. Larger fixtures must release precisely
   the excess trees first. The runner then advances an injected clock to release the rest.
   Generated changes must invalidate capacity without triggering ordinary searches or Recents.
4. **Verify** reopens the changed index with zero startup reads and checks the updated data.
5. **Refresh** sends a recursive event for the whole root. It tests parallel reads of siblings and
   the delayed refresh of generated trees.
6. **Repair** simulates incomplete filesystem history. The worker visits the directories in index order
   and checkpoints its progress. Both refresh and repair must visit every folder exactly once
   and preserve file counts and sizes.

Two more processes test the upgrade after the full-record trial. **Convert** opens the same
encrypted checkpoint with the compact policy and packs it without a rescan. **Converted** verifies
the smaller store in a fresh process. This tests the conversion algorithm with current-format data.
This conversion replaces a current-format database in place, so its physical writes include rollback
data for that database. An upgrade from v10 writes a separate v11 file and keeps v10 intact. The Swift
tests also import encrypted databases from older formats.

Every phase checks logical size, allocated size and file count in nested directories and at the root.
It checks a source search and verifies that ordinary results omit generated files. Neither size
lookups nor ordinary searches may read the directory tree. An explicit search in a generated
directory must find the current names and sizes. The compact mode reads just that directory.
It must keep every directory and ordinary file, with zero deleted rows after generated file churn.

## Reading the report

- Footprint is the process's current physical footprint after the phase. Peak is its lifetime
  high-water mark up to that point. Both come from macOS process accounting.
- Store is the length of the encrypted database. The JSON report also records `nameBytes`, the
  size of the stored UTF-8 name pool. Both row count and name bytes must survive each restart.
  Writes are process physical disk writes.
  CPU and wall time include worker startup in every phase. File construction inside the reader
  is included in build and refresh time.
- Lookup is the 95th percentile of 2,048 checks through the nonblocking store read used by views.
  Search measures a plain name query across all projects. Project measures the same query inside the
  first project. Each elapsed time is followed by the process CPU time across all threads for that query.
  Scoped measures a search inside one generated directory. Checks and queries run after the phase
  counters are sampled.
- The standard fixture requires at least a 25% reduction in median footprint and database size on
  both fresh-process loads, the refresh, the repair and the load after conversion. All workloads enforce structural
  and correctness checks. Compare latencies on the same machine because system load affects them.

This workload intentionally emphasizes generated files. Run a second mix to see how ordinary files
affect the savings. For example, the following puts 4,096 Swift files and 1,536 generated files
in each project.

```sh
python3 benchmarks/index-memory/run.py --sources 4096 --folders 8 --files 64 \
  --trials 3 --output build/index-memory-mixed.json
```

Use `--events files` to replace the four folder notifications with a removal and creation for each
replaced file. The default tree then sends 147,456 individual events in batches of at most 256.
The same limits on listings and retained rows apply. CI and release checks use one paired trial in this mode.

```sh
python3 benchmarks/index-memory/run.py --events files --output build/index-memory-events.json
```

To stress the read budget during scanning and repair, use wide project folders. This case has
1,048,576 source files and 294,912 generated files.

```sh
python3 benchmarks/index-memory/run.py --projects 128 --sources 8192 --files 128 --folders 6 \
  --events files --trials 3 --output build/index-memory-wide.json
```

By default the same Swift names occur in each project. Repeat the wide test with
`--unique-sources` to measure a million distinct Swift names. Both policies see identical
paths in each trial, and each project must still return its own match.

To test the runner and executable together, including invalid requests, redirected directories and
bursts that exceed the waiting budget, use the built product.

```sh
products="$(scripts/swift-macos.sh build -c release --scratch-path .build/benchmarks/index-memory --show-bin-path)"
STRATA_INDEX_MEMORY_BENCH="$products/StrataIndexMemoryBench" python3 -m unittest discover -s benchmarks/index-memory
```

For physical writes across mixed file operations, use the [index write benchmark](../index-writes/README.md).
The [content benchmark](../semantic-index/README.md) measures the separate semantic index.
