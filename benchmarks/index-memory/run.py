#!/usr/bin/env python3
"""Measure the file index and verify nested sizes across churn and fresh-process reloads."""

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

REPO = Path(__file__).resolve().parents[2]
STANDARD = dict(projects=16, folders=24, files=512, sources=256, rounds=3)
PHASES = ("build", "reopen", "churn", "verify", "refresh", "repair")
MODES = ("full", "compact")
CONVERSION = ("convert", "converted")
PHASE_TIMEOUT_SECONDS = 600
SEARCH_TIMES = ("searchNanoseconds", "searchCpuNanoseconds", "projectSearchNanoseconds",
                "projectSearchCpuNanoseconds", "scopedSearchNanoseconds")


def require(ok, message):
    if not ok:
        raise RuntimeError(message)


def build():
    environment = os.environ.copy()
    environment.setdefault("DEVELOPER_DIR", "/Applications/Xcode.app/Contents/Developer")
    scratch = REPO / ".build" / "benchmarks" / "index-memory"
    command = ["scripts/swift-macos.sh", "build", "-c", "release", "--product", "StrataIndexMemoryBench",
               "--scratch-path", str(scratch), "--disable-automatic-resolution", "--jobs", "4"]
    subprocess.run(command, cwd=REPO, env=environment, check=True, stdout=sys.stderr)
    output = subprocess.check_output(command + ["--show-bin-path"], cwd=REPO, env=environment, text=True)
    return Path(output.strip()) / "StrataIndexMemoryBench"


def trial(binary, workload, mode):
    with tempfile.TemporaryDirectory(prefix="strata-index-memory-") as directory:
        root = Path(directory).resolve()
        (root / "files").mkdir(mode=0o700)
        (root / "state").mkdir(mode=0o700)
        key = base64.b64encode(secrets.token_bytes(32)).decode("ascii")

        def measure(phase, detail):
            request = dict(workload, directory=str(root), key=key, phase=phase, mode=detail)
            try:
                result = subprocess.run([binary], input=json.dumps(request), text=True,
                                        stdout=subprocess.PIPE, check=True, timeout=PHASE_TIMEOUT_SECONDS)
                return json.loads(result.stdout)
            except (subprocess.SubprocessError, json.JSONDecodeError) as error:
                raise RuntimeError(f"{detail} {phase} failed. {error}") from error

        phases = {phase: measure(phase, mode) for phase in PHASES}
        if mode == "full":
            # Use the same saved data after churn, first for conversion and then another cold load.
            for phase in CONVERSION:
                phases[phase] = measure("verify", "compact")
        return phases


def phases_for(mode):
    return PHASES + CONVERSION if mode == "full" else PHASES


def check(workload, mode, phases):
    projects = workload["projects"]
    generated_folders = 3 * projects * workload["folders"]
    directories = 1 + 4 * projects + generated_folders
    retained = directories + projects * (workload["sources"] + 1)
    for phase in phases_for(mode):
        row = phases[phase]
        fields = ("records", "deleted", "nameBytes", "listings", "footprintBytes", "peakBytes", "storeBytes",
                  "physicalWrites", "cpuNanoseconds", "wallNanoseconds", "lookupP95Nanoseconds",
                  *SEARCH_TIMES)
        require(isinstance(row, dict) and all(type(row.get(key)) is int and row[key] >= 0 for key in fields),
                f"{mode} {phase} has missing or invalid measurements")
        compact = mode == "compact" or phase in CONVERSION
        kept = retained if compact else retained + generated_folders * workload["files"]
        require(row["records"] - row["deleted"] == kept, f"{mode} {phase} retained the wrong number of entries")
        expected_reads = {"build": directories, "refresh": directories, "repair": directories,
                          "churn": 3 * projects * workload["rounds"]}.get(phase, 0)
        require(row["listings"] == expected_reads, f"{mode} {phase} listed unexpected directories")
        require(0 < row["footprintBytes"] <= row["peakBytes"], f"{mode} {phase} has invalid footprint counters")
        require(0 < row["nameBytes"] <= row["storeBytes"], f"{mode} {phase} has invalid name or store bytes")
        if compact:
            require(row["deleted"] == 0, f"{phase} accumulated deleted generated records")
    for before, after in (("build", "reopen"), ("churn", "verify")):
        for field in ("records", "nameBytes"):
            require(phases[before][field] == phases[after][field], f"{mode} changed {field} after {after}")
    for phase in ("refresh", "repair"):
        require(phases[phase]["records"] <= phases["verify"]["records"], f"{mode} grew during an unchanged {phase}")


def summarize(results):
    print("Medians in MiB and milliseconds. Lookup p95 in microseconds.")
    print("Mode     Phase        Records   Footprint    Peak   Store  Writes    CPU    Wall   Lookup  Search     CPU Project     CPU  Scoped")
    for mode in MODES:
        for phase in phases_for(mode):
            rows = [sample[mode][phase] for sample in results]
            memory = [median(row[key] for row in rows) / 2**20
                      for key in ("footprintBytes", "peakBytes", "storeBytes", "physicalWrites")]
            times = [median(row[key] for row in rows) / 1e6 for key in ("cpuNanoseconds", "wallNanoseconds")]
            lookup = median(row["lookupP95Nanoseconds"] for row in rows) / 1e3
            searches = [median(row[key] for row in rows) / 1e6 for key in SEARCH_TIMES]
            print(f"{mode:<8} {phase:<9} {rows[0]['records']:10,}   {memory[0]:9.1f}" +
                  "".join(f" {n:7.1f}" for n in memory[1:] + times + [lookup]) +
                  "".join(f" {n:7.3f}" for n in searches))


def check_standard(results):
    for phase in ("reopen", "verify", "refresh", "repair"):
        for key in ("footprintBytes", "storeBytes"):
            full = median(row["full"][phase][key] for row in results)
            compact = median(row["compact"][phase][key] for row in results)
            require(compact <= full * 0.75, f"{phase} {key} fell by less than 25%")
    for key in ("footprintBytes", "storeBytes"):
        full = median(row["full"]["verify"][key] for row in results)
        converted = median(row["full"]["converted"][key] for row in results)
        require(converted <= full * 0.75, f"converted {key} fell by less than 25%")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for key, default in STANDARD.items():
        parser.add_argument("--" + key, type=int, default=default)
    parser.add_argument("--events", choices=("folders", "files"), default="folders",
                        help="simulate folder notifications or a delete and create per generated file")
    parser.add_argument("--unique-sources", action="store_true", help="give every Swift file a distinct name")
    parser.add_argument("--trials", type=int, default=3)
    parser.add_argument("--binary", type=Path)
    parser.add_argument("--output", type=Path)
    args = parser.parse_args()
    workload = {key: vars(args)[key] for key in STANDARD}
    if min(*workload.values(), args.trials) < 1:
        parser.error("workload dimensions and trials must be positive")
    standard = workload == STANDARD
    workload.update(events=args.events, uniqueSources=args.unique_sources)
    if args.output and args.output.exists():
        parser.error("choose a new report path")
    binary = args.binary.resolve() if args.binary else build()
    results = []
    for index in range(args.trials):
        sample = {}
        for mode in (MODES if index % 2 == 0 else reversed(MODES)):
            sample[mode] = trial(binary, workload, mode)
            check(workload, mode, sample[mode])
        results.append(sample)
        print(f"Verified trial {index + 1} of {args.trials}", flush=True)
    summarize(results)
    if args.output:
        report = dict(workload=workload, trials=results, macOS=platform.mac_ver()[0],
                      architecture=platform.machine(), binarySHA256=hashlib.sha256(binary.read_bytes()).hexdigest())
        args.output.parent.mkdir(parents=True, exist_ok=True)
        with args.output.open("x", encoding="utf-8") as file:
            json.dump(report, file, indent=2)
            file.write("\n")
    if standard:
        check_standard(results)


if __name__ == "__main__":
    try:
        main()
    except (OSError, RuntimeError, subprocess.SubprocessError, ValueError) as error:
        sys.exit(f"Index memory benchmark failed. {error}")
