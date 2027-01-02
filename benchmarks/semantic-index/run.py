#!/usr/bin/env python3
"""Measure the production content index in fresh processes on disposable fixtures."""

import argparse
import base64
import hashlib
import json
import os
from pathlib import Path
import platform
import secrets
from statistics import median
import subprocess
import sys
import tempfile

import fixtures

REPO = Path(__file__).resolve().parents[2]
STANDARD = dict(documents=1600, text_bytes=1870, checkpoint_every=20, model="word")
BUILD_SIZE_MULTIPLE = 4
SINGLE_CHANGE_BYTES = 256 * 1024


def require(ok, message):
    if not ok:
        raise RuntimeError(message)


def build():
    environment = os.environ.copy()
    environment.setdefault("DEVELOPER_DIR", "/Applications/Xcode.app/Contents/Developer")
    command = ["scripts/swift-macos.sh", "build", "-c", "release", "--product", "StrataSemanticBench"]
    subprocess.run(command, cwd=REPO, env=environment, check=True, stdout=sys.stderr)
    output = subprocess.check_output(command + ["--show-bin-path"], cwd=REPO, env=environment, text=True)
    return Path(output.strip()) / "StrataSemanticBench"


class Trial:
    def __init__(self, binary, root, workload):
        self.binary = binary
        self.root = root
        self.key = base64.b64encode(secrets.token_bytes(32)).decode("ascii")
        self.workload = workload
        self.results = {}
        fixtures.populate(root, workload["documents"], workload["text_bytes"])

    def run(self, label, action="update", *, warm=False, stop_after=0, query="", expected_exit=0):
        request = dict(root=str(self.root), key=self.key, action=action, model=self.workload["model"],
                       checkpointEvery=self.workload["checkpoint_every"], warm=warm, stopAfter=stop_after, query=query)
        result = subprocess.run([self.binary], input=json.dumps(request), stdout=subprocess.PIPE, text=True)
        require(result.returncode == expected_exit, f"{label} exited with {result.returncode}, expected {expected_exit}")
        if expected_exit:
            return
        measurement = json.loads(result.stdout)
        self.results[label] = measurement
        return measurement

    def verify(self, label, count, number=0, version=0, deleted=None):
        measurement = self.run(label, "reopen", query=fixtures.marker(number, version))
        names = [fixtures.name(i) for i in range(count) if i != deleted]
        expected = hashlib.sha256("\n".join(names).encode("ascii")).hexdigest()
        require(measurement["namesDigest"] == expected and measurement["indexed"] == len(names),
                f"{label} recovered a different set of documents")
        require(measurement.get("firstHit") == fixtures.name(number), f"{label} lost the expected passage")
        require(measurement["wordBytes"] > 0 and (measurement["sentenceBytes"] > 0) == (self.workload["model"] == "both"),
                f"{label} loaded unexpected vector storage")

    def measure(self):
        count = self.workload["documents"]
        initial = self.run("build")
        require(initial["processed"] == initial["indexed"] == count, "Build did not finish")
        interval = self.workload["checkpoint_every"]
        if self.workload["model"] != "native":
            expected = list(range(interval, count, interval)) + [count] if interval else [count]
            require(initial["checkpoints"] == expected, f"Unexpected checkpoints {initial['checkpoints']}")
        check_catalog("build", initial)
        idle = self.run("catalog")
        check_catalog("catalog", idle)
        check_unchanged("catalog", idle, count)
        scoped = self.run("scope", "scope", query=fixtures.marker(0, 0))
        check_unchanged("scope", scoped, count)
        self.verify("reopen", count)
        check_scope(scoped, self.results["reopen"])
        check_unchanged("unchanged", self.run("unchanged", warm=True), count)
        changed = min(9, count - 1)
        fixtures.write(self.root, changed, self.workload["text_bytes"], version=1)
        edit = self.run("edit", warm=True)
        require(edit["processed"] == 1 and edit["indexed"] == count, "Edit did not process exactly one document")
        self.verify("edited", count, changed, version=1)
        fixtures.document(self.root, changed).unlink()
        deletion = self.run("delete", warm=True)
        require(deletion["processed"] == 0 and deletion["indexed"] == count - 1, "Deletion reindexed other documents")
        self.verify("deleted", count, deleted=changed)
        return self.results

    def recover(self):
        # The clock advances after every 20th document. Only 60 of 73 have committed at the abrupt stop.
        self.run("stop", "stop", stop_after=73, expected_exit=45)
        self.verify("afterStop", 60)
        cancelled = self.run("cancel", "cancel", stop_after=13, warm=True)
        require(cancelled["indexed"] == 73, "Cancellation lost finished work")
        self.verify("afterCancel", 73)
        resumed = self.run("resume", warm=True)
        require(resumed["processed"] == 27 and resumed["indexed"] == 100, "Resume repeated completed work")
        self.run("interrupt", "interruptTransaction", expected_exit=46)
        folder = self.root / "state" / "semantic"
        require(any(path.stat().st_size > 0 for path in folder.glob("*-journal")), "Missing rollback journal")
        self.verify("afterRollback", 100)
        require(not list(folder.glob("*-journal")), "Recovery left a rollback journal")
        return self.results


def check_scope(scoped, full):
    require(scoped.get("firstHit") == fixtures.name(0), "Scoped search lost its passage marker")
    require(scoped["wordBytes"] > 0, "Scoped search loaded no document vectors")
    # Small corpora can share an allocation size with a single long document.
    if scoped["indexed"] >= 100:
        require(scoped["wordBytes"] < full["wordBytes"], "Scoped search loaded the entire library")


def check_catalog(phase, result):
    require(result["wordBytes"] == result["sentenceBytes"] == 0, f"{phase} retained passage vectors without a query")


def check_unchanged(phase, result, count):
    require(result["processed"] == 0 and result["indexed"] == count and result["physicalBytes"] == 0
            and result["sqlite"]["writeCalls"] == 0, f"{phase} changed documents or wrote data")


def trial(binary, workload, recovery=False):
    with tempfile.TemporaryDirectory(prefix="strata-semantic-") as directory:
        current = Trial(binary, Path(directory).resolve(), workload)
        return current.recover() if recovery else current.measure()


def summarize(trials):
    print("Medians in decimal MB. Footprint is measured at phase end. Peak covers the process lifetime.")
    print("Phase       Physical   Logical  Database   Journal     Store Footprint      Peak    CPU(s)   Wall(s)")
    for phase in trials[0]:
        rows = [run[phase] for run in trials]
        values = [median(row[key] for row in rows) / 1e6 for key in ("physicalBytes", "logicalBytes")]
        values += [median(row["sqlite"][key] for row in rows) / 1e6 for key in ("databaseBytes", "journalBytes")]
        values += [median(row[key] for row in rows) / 1e6 for key in ("storeBytes", "footprintBytes", "peakBytes")]
        values += [median(row[key] for row in rows) / 1e9 for key in ("cpuNanoseconds", "wallNanoseconds")]
        print(f"{phase:<10}" + "".join(f"{value:10.3f}" for value in values))
        if "idleBytes" in rows[0]:
            query, idle = (median(row[key] for row in rows) / 1e6 for key in ("queryBytes", "idleBytes"))
            cpu_ms = median(row["queryCpuNanoseconds"] for row in rows) / 1e6
            print(f"           Warm query CPU {cpu_ms:.3f} ms, after search {query:.3f} MB, cache released {idle:.3f} MB")


def check_limits(trials):
    for run in trials:
        build_bytes = run["build"]["physicalBytes"]
        require(0 < build_bytes < BUILD_SIZE_MULTIPLE * run["build"]["storeBytes"],
                f"Expected positive build writes below {BUILD_SIZE_MULTIPLE} times the final database size")
        for phase in ("edit", "delete"):
            require(0 < run[phase]["physicalBytes"] <= SINGLE_CHANGE_BYTES,
                    f"Expected positive {phase} writes up to {SINGLE_CHANGE_BYTES} bytes")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--documents", type=int, default=STANDARD["documents"])
    parser.add_argument("--text-bytes", type=int, default=STANDARD["text_bytes"], help="0 for mixed lengths and vocabulary")
    parser.add_argument("--checkpoint-every", type=int, help="documents per simulated 30 seconds, 0 for completion only")
    parser.add_argument("--model", choices=("word", "both", "native"), default=STANDARD["model"])
    parser.add_argument("--trials", type=int, default=3)
    parser.add_argument("--output", type=Path)
    parser.add_argument("--binary", type=Path, help="use this prebuilt optimized helper")
    args = parser.parse_args()
    if args.model == "native" and args.checkpoint_every is not None:
        parser.error("native measurements use the real clock")
    if args.checkpoint_every is None:
        args.checkpoint_every = 0 if args.model == "native" else STANDARD["checkpoint_every"]
    if not (2 <= args.documents <= 40_000 and 0 <= args.checkpoint_every <= 40_000 and args.trials > 0):
        parser.error("use 2…40000 documents, 0…40000 documents per checkpoint and at least one trial")
    if args.text_bytes and not 64 <= args.text_bytes <= 40_000:
        parser.error("use 0 or 64…40000 text bytes")
    if args.output and args.output.exists():
        parser.error("choose a new report path")
    workload = {key: vars(args)[key] for key in STANDARD}
    binary = args.binary.resolve() if args.binary else build()
    recovery = trial(binary, dict(STANDARD, documents=100), recovery=True)
    print("Fresh processes recovered 60 documents after abrupt exit, 73 after cancellation, 100 after rollback.")
    trials = []
    for number in range(args.trials):
        result = trial(binary, workload)
        trials.append(result)
        print(f"Trial {number + 1} observed {len(result['build']['checkpoints'])} build checkpoints", flush=True)
    summarize(trials)
    if args.output:
        report = dict(workload=workload, trials=trials, recovery=recovery, macOS=platform.mac_ver()[0],
                      architecture=platform.machine(), binarySHA256=hashlib.sha256(binary.read_bytes()).hexdigest())
        args.output.parent.mkdir(parents=True, exist_ok=True)
        with args.output.open("x", encoding="utf-8") as file:
            json.dump(report, file, indent=2)
            file.write("\n")
    if workload == STANDARD:
        check_limits(trials)
        print("Standard write limits passed.")


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, ValueError, OSError, subprocess.CalledProcessError) as error:
        sys.exit(f"Benchmark failed. {error}")
