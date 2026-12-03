#!/usr/bin/env python3
"""Measure the file writer and Strata's encrypted index separately for each operation."""
import argparse
import datetime as dt
import hashlib
import json
import os
from pathlib import Path
import platform
import subprocess
import sys
import tempfile
import time
import uuid

from native import Indexer, explain, optimized_helper, snapshot, verify
from accounting import CONTROLS, counter_delta, delta, evaluate
from report import show
import sustained
from workload import OPERATIONS, Payload, Workload, inspect

REPO = Path(__file__).resolve().parents[2]


def cost(first, last):
    return counter_delta(first["counters"], last["counters"])


def measure_writer(fixture, step, indexer, changed_paths, changed_objects):
    pairs = fixture.plan(step)
    paths = fixture.observed_paths(pairs)
    before = inspect(paths, fixture.hash_content)
    start = indexer.send("sample")
    content, folders = fixture.perform(pairs, step)
    end = indexer.send("sample")
    after = inspect(paths, fixture.hash_content)
    observed = fixture.verify_step(before, after, content)
    for path in before.keys() | after.keys():
        if before.get(path) != after.get(path):
            changed_paths.add(path)
            changed_objects.update(view[path].identity for view in (before, after) if path in view)
    before_scope = {p for p in before if p.is_relative_to(fixture.base)}
    after_scope = {p for p in after if p.is_relative_to(fixture.base)}
    return {"changes": observed, "contentBytes": content, "operations": len(pairs) if observed else 0,
            "pathsEntered": len(after_scope - before_scope), "pathsLeft": len(before_scope - after_scope),
            "writer": delta(start["counters"]["writer"], end["counters"]["writer"])}, folders


def measure_checkpoint(indexer, operation, folders, explain_this_step):
    if explain_this_step:
        snapshot(indexer.root, "before", indexer.timeout)
    start = indexer.send("sample")
    since = time.monotonic_ns()
    saved = indexer.send("cursorOnly") if operation == "cursor-only" else indexer.send("checkpoint", folders=folders)
    elapsed = time.monotonic_ns() - since
    if explain_this_step:
        snapshot(indexer.root, "after", indexer.timeout)
    index_cost = cost(start, saved)
    del index_cost["writer"]
    return dict(index_cost, cursor=saved["cursor"], eventFolders=len(folders), wallNanoseconds=elapsed)


def trial(binary, operation, settings, payloads, timeout, explain_step):
    with tempfile.TemporaryDirectory(prefix="strata-index-cost-") as directory:
        root = Path(directory).resolve()
        token = str(uuid.uuid4())
        (root / ".fixture").write_text(token)
        (root / "state").mkdir()
        if explain_step:
            for name in ("before", "after"):
                (root / name).mkdir()
        files = root / "files"
        files.mkdir()
        fixture = Workload(files, operation, settings["rounds"], settings["batch"], payloads,
                           settings["sync"] == "fsync", settings["treeFiles"])
        fixture.seed()
        checkpoints = []
        changed_paths, changed_objects = set(), set()
        with Indexer(binary, root, token, settings["surrounding"], timeout) as indexer:
            start = indexer.ready
            for step in range(settings["rounds"]):
                changes, folders = measure_writer(fixture, step, indexer, changed_paths, changed_objects)
                checkpoint = measure_checkpoint(indexer, operation, folders, step + 1 == explain_step)
                checkpoints.append(dict(changes, **checkpoint, number=step + 1))
            cursor = checkpoints[-1]["cursor"]
            minimum = start["cursor"] if operation in CONTROLS else cursor
            before_verification = verify(binary, root, token, minimum, cursor, timeout)
            before_fold = indexer.send("sample")
            final = indexer.send("fold")
        verified = verify(binary, root, token, minimum, final["cursor"], timeout)
        if verified != before_verification:
            raise RuntimeError("Cleanup changed a previously verified checkpoint")
        if explain_step:
            details = explain(binary, root, token, timeout)
            if "columns" not in details or "databasePages" not in details:
                raise ValueError("The diagnostic helper does not support column and main-file page comparisons")
            checkpoints[explain_step - 1].update(details)
        return {"operation": operation, "checkpoints": checkpoints, "total": cost(start, final),
                "distinctChangedPaths": len(changed_paths), "distinctFileIdentities": len(changed_objects),
                "fold": cost(before_fold, final), "deliveredCursor": final["cursor"], **verified}


def publish(path, report):
    path.parent.mkdir(parents=True, exist_ok=True)
    # Write a complete result, never replace an earlier run at the same path.
    with tempfile.NamedTemporaryFile(dir=path.parent, mode="w") as stream:
        json.dump(report, stream, indent=2)
        stream.write("\n")
        stream.flush()
        os.link(stream.name, path)


def positive(value):
    count = int(value)
    if count < 1:
        raise argparse.ArgumentTypeError("must be positive")
    return count


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--operations", nargs="+", choices=OPERATIONS, default=list(OPERATIONS))
    parser.add_argument("--rounds", type=positive, default=16, help="durable checkpoints per trial")
    parser.add_argument("--batch", type=positive, default=4, help="file operations per checkpoint")
    parser.add_argument("--trials", type=positive, default=3)
    parser.add_argument("--surrounding", type=int, default=120_000, help="unchanged synthetic entries in a sibling folder")
    parser.add_argument("--file-bytes", type=positive, default=4096)
    parser.add_argument("--tree-files", type=positive, default=32, help="children of each folder moved into or out of scope")
    parser.add_argument("--sync", choices=("fsync", "buffered"), default="fsync")
    parser.add_argument("--timeout", type=positive, default=180, help="maximum seconds for one native request")
    parser.add_argument("--sustained-timeout", type=positive, default=sustained.DEFAULT_STAGE_TIMEOUT, help="maximum seconds for one 960-save workload stage")
    parser.add_argument("--explain-step", type=positive, help="decode before/after snapshots of this checkpoint")
    parser.add_argument("--output", type=Path, help="new JSON report path")
    parser.add_argument("--binary", type=Path, help="use a prebuilt native helper instead of building optimized")
    scope = parser.add_mutually_exclusive_group()
    scope.add_argument("--operations-only", action="store_true", help="skip the mixed 960-save budget check for a diagnostic run")
    scope.add_argument("--sustained-binary", type=Path, help="companion StrataIndexReplayCheck from the same build as --binary")
    args = parser.parse_args()
    if not 0 <= args.surrounding < 2**31 - 1 or len(set(args.operations)) != len(args.operations):
        parser.error("Use a nonnegative surrounding count within Strata’s entry limit and list each operation once")
    if sys.platform != "darwin":
        parser.error("The benchmark uses native macOS process resource counters")
    if args.explain_step and args.explain_step > args.rounds:
        parser.error("--explain-step must be within the trial")
    if not args.operations_only and bool(args.binary) != bool(args.sustained_binary):
        parser.error("Use both helpers from the same build or select --operations-only")
    timestamp = dt.datetime.now(dt.timezone.utc)
    out = args.output or REPO / "build/benchmarks/index-writes" / (timestamp.strftime("%Y%m%dT%H%M%SZ") + f"-{os.getpid()}.json")
    if out.exists():
        parser.error(f"Report already exists: {out}")
    settings = {"operations": sorted(args.operations), "rounds": args.rounds, "batch": args.batch,
                "fileBytes": args.file_bytes, "treeFiles": args.tree_files, "surrounding": args.surrounding, "sync": args.sync,
                "explainStep": args.explain_step}
    binary = args.binary.resolve() if args.binary else optimized_helper(REPO)
    payloads = [Payload(i, args.file_bytes) for i in range(2)]
    def git(*options):
        return subprocess.check_output(["git", "-C", REPO, *options], text=True).strip()
    report = {"schema": 2, "workload": settings, "provenance": {
        "startedUTC": timestamp.isoformat(), "macOS": platform.mac_ver()[0], "machine": platform.machine(),
        "hardwareModel": subprocess.check_output(["/usr/sbin/sysctl", "-n", "hw.model"], text=True).strip(),
        "checkout": git("rev-parse", "HEAD"), "checkoutDirty": bool(git("status", "--porcelain")),
        "customBinary": bool(args.binary), "binarySHA256": hashlib.sha256(binary.read_bytes()).hexdigest()
    }, "trials": []}
    if not args.operations_only:
        replay = args.sustained_binary.resolve() if args.sustained_binary else optimized_helper(REPO, "StrataIndexReplayCheck")
        report["provenance"]["sustainedBinarySHA256"] = hashlib.sha256(replay.read_bytes()).hexdigest()
        report["sustained"] = sustained.measure(replay, sustained.DEFAULT_CHECKPOINTS, args.sustained_timeout)
    for iteration in range(args.trials):
        operations = args.operations if iteration % 2 == 0 else list(reversed(args.operations))
        for operation in operations:
            print(f"Trial {iteration + 1}/{args.trials}  {operation}", file=sys.stderr, flush=True)
            result = trial(binary, operation, settings, payloads, args.timeout, args.explain_step)
            report["trials"].append(dict(result, trial=iteration + 1))
    report["accounting"] = evaluate(report)
    publish(out, report)
    show(report)
    print(f"Report: {out}")
    failed_budget = "sustained" in report and not report["sustained"]["withinBudget"]
    return 2 if failed_budget or report["accounting"]["findings"] else 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, KeyError, RuntimeError, subprocess.SubprocessError) as error:
        sys.exit(f"Benchmark failed: {error}")
