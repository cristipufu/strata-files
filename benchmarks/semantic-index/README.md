# Content index benchmark

Run on Apple silicon with Strata Files’ Xcode toolchain and Python 3.9 or later.

```sh
python3 benchmarks/semantic-index/run.py --output build/semantic-index.json
```

The runner builds the optimized Swift helper through SwiftPM. To reuse an existing build, pass
`--binary .build/release/StrataSemanticBench`. Choose a fresh report path each time. The runner
prints medians and saves the individual measurements, workload, helper checksum and recovery
results. Optimized CI runs one standard trial.

## What runs

The parent writes generated documents with distinct modification times. Each trial has a private
temporary folder and a random key supplied to each child on standard input. Each phase starts a
new process. The helper uses Strata's scanner, text extraction, chunking, term scoring, embedding
queues, Float16 conversion, encrypted storage and search. It has no application storage or Keychain
access. The parent removes the fixture on exit.

The standard trial builds 1,600 documents of 1,870 ASCII bytes. The injected clock advances by
30 seconds on every twentieth document to exercise 80 checkpoints. A second process scans the
unchanged tree using just the saved catalog. Both phases must finish with zero vector storage.
A scoped query in a fresh process checks a unique passage in a one-document project. For
libraries with at least 100 documents this must use less vector storage than a global search.
Another process opens the full index and checks the complete set of names and a unique passage marker.
The helper measures CPU time for the warm marker query alone and records the footprint after the query.
It triggers the same cache release as a memory pressure warning, checks that the catalog kept every
document and both vector buffers are empty, then records the footprint again. The runner repeats
verification after an edit that leaves the file size unchanged and after a deletion.

The warm unchanged scan, catalog scan and scoped search must process zero new documents and write zero
bytes. Warm phases load searchable passages before measurement. Each phase reports the footprint when
its work finishes and the highest footprint observed since the process started.

Before the timed trials the runner checks restart behavior on a separate 100-document fixture.

1. Exit after 73 documents without cancelling or saving. A new process must recover the first 60.
2. Resume and cancel after 13 more documents. A new process must recover all 73. The next pass
   must process exactly 27.
3. Interrupt a real SQLCipher transaction after a dirty page reaches the database. Verify that a
   rollback journal exists, then reopen and check that all 100 original names and the marker survive.

## Vary one condition

```sh
# Save only on completion. One save can include several bounded transactions.
python3 benchmarks/semantic-index/run.py --checkpoint-every 0 --output build/completion.json

# Long documents, up to 24 passages each, with 80 scheduled checkpoints.
python3 benchmarks/semantic-index/run.py --documents 5920 --text-bytes 24000 \
  --checkpoint-every 74 --trials 1 --output build/long.json

# Store sentence and word vectors together.
python3 benchmarks/semantic-index/run.py --model both --output build/both.json

# Use Apple's on-device word embeddings, mixed lengths and the real 30-second clock.
python3 benchmarks/semantic-index/run.py --model native --documents 4800 --text-bytes 0 \
  --trials 1 --output build/native.json
```

The default model supplies a reproducible unit vector per passage. Synthetic query checks use
the keyword signal alone because the generated vectors have no linguistic meaning. Native mode
uses the app's embedder for indexing and queries, its normal pause between files and the actual
clock. Elapsed time and the number of checkpoints vary with system load, power and thermal state.
Use matching workloads and the same machine when comparing revisions.

## Reading the numbers

- Physical and logical bytes are deltas in macOS process counters from `proc_pid_rusage`.
  They cover the index process alone. Fixture generation, other app activity and SSD wear
  are outside this measurement.
- Database and journal bytes count successful SQLCipher file writes through the same benchmark
  tracing layer as the [file index benchmark](../index-writes/README.md). These numbers overlap
  the process counters and must not be added to them.
- Checkpoints record the processed counts at which progress first observes new database writes.
  Several transactions between progress callbacks count as one checkpoint.
- Store size is the active encrypted database length. Peak is the process lifetime maximum physical
  footprint, including any warm load. Search verification runs after the cold load measurement.
- The standard trial checks a rebuild below four times the final database size and a ceiling of
  256 KiB for each isolated edit and deletion. These limits leave room for journal and page
  placement differences while catching a return to full rewrites. Other workloads keep the
  correctness, restart and zero-write checks. A failed limit exits nonzero after saving the report.
