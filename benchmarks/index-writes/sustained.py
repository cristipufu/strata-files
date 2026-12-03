#!/usr/bin/env python3
"""Repeat the release suite's eight-repository workload for a chosen number of saves."""
import argparse
import contextlib
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile

from native import optimized_helper
from accounting import sustained_intervals


DEFAULT_CHECKPOINTS = 960
DEFAULT_STAGE_TIMEOUT = 720


def run_stage(args, timeout):
    with subprocess.Popen(args, stdout=subprocess.PIPE, start_new_session=True) as process:
        try:
            output, _ = process.communicate(timeout=timeout)
        except BaseException:
            # The sustained writer starts its own file generator. End both before removing the fixture.
            with contextlib.suppress(ProcessLookupError):
                os.killpg(process.pid, signal.SIGKILL)
            process.communicate()
            raise
        return subprocess.CompletedProcess(args, process.returncode, output)


def measure(binary, rounds, timeout):
    with tempfile.TemporaryDirectory(prefix="strata-test-index-writes-") as directory:
        root = Path(directory).resolve() / "sustained"
        root.mkdir()
        for stage in ("seed", "writer", "reopen"):
            result = run_stage([binary, "--sustained-" + stage, root, str(rounds)], timeout)
            if stage == "reopen" and result.returncode in (0, 2):
                measurement = json.loads(result.stdout)
                if measurement["checkpoints"] != rounds:
                    raise ValueError("The sustained helper ran a different number of checkpoints")
                samples = measurement.pop("samples", None)
                if not isinstance(samples, list):
                    raise ValueError("The sustained helper does not support this version of transaction accounting")
                profile = sustained_intervals(samples, rounds)
                difference = measurement["physicalBytes"] - profile["total"]["index"]["physicalBytes"]
                if difference:
                    profile["findings"].append({"rule": "mixed workload total differs from its independent process counter",
                                               "firstDifferenceBytes": difference})
                measurement["profile"] = profile
                within_budget = (measurement["physicalBytes"] < measurement["physicalLimitBytes"]
                                 and measurement["logicalBytes"] < measurement["logicalLimitBytes"])
                if within_budget != (result.returncode == 0):
                    raise ValueError("The sustained helper disagreed with its reported write budgets")
                return dict(measurement, recovered=True, withinBudget=within_budget)
            result.check_returncode()


def summary(result):
    status = "PASS" if result["withinBudget"] else "FAIL"
    return (f'Sustained write budget {status} over {result["checkpoints"]} checkpoints in {result["repositories"]} repositories. '
            f'Physical {result["physicalBytes"]/1e6:.2f} MB (limit {result["physicalLimitBytes"]/1e6:.2f} MB), '
            f'logical {result["logicalBytes"]/1e6:.2f} MB (limit {result["logicalLimitBytes"]/1e6:.2f} MB). '
            f'Final cleanup {result["finalFoldBytes"]/1e6:.2f} MB included. Forced-exit recovery passed.')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--rounds", type=int, default=DEFAULT_CHECKPOINTS, help="checkpoints across eight repositories")
    parser.add_argument("--timeout", type=int, default=DEFAULT_STAGE_TIMEOUT, help="maximum seconds for each stage")
    args = parser.parse_args()
    if min(args.rounds, args.timeout) < 1:
        parser.error("--rounds and --timeout must be positive")
    binary = optimized_helper(Path(__file__).resolve().parents[2], "StrataIndexReplayCheck")
    result = measure(binary, args.rounds, args.timeout)
    print(summary(result))
    for finding in result["profile"]["findings"]:
        print("Accounting:", finding)
    return 0 if result["withinBudget"] and not result["profile"]["findings"] else 2


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, KeyError, RuntimeError, subprocess.SubprocessError) as error:
        sys.exit(f"Sustained benchmark failed: {error}")
