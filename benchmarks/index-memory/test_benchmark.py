import base64
import contextlib
import copy
import io
import json
import os
from pathlib import Path
import secrets
import subprocess
import tempfile
import unittest
from unittest import mock

import run


class IndexMemoryChecks(unittest.TestCase):
    def setUp(self):
        self.workload = dict(projects=2, folders=3, files=5, sources=4, rounds=2, uniqueSources=False)
        self.sample = {
            mode: {
                phase: dict(records=127 if mode == "full" else 37, deleted=0, nameBytes=15,
                            footprintBytes=usage, peakBytes=usage + 1, storeBytes=usage, listings=listings,
                            cpuNanoseconds=3, wallNanoseconds=7, physicalWrites=0, lookupP95Nanoseconds=1,
                            searchNanoseconds=3, searchCpuNanoseconds=4, projectSearchNanoseconds=2,
                            projectSearchCpuNanoseconds=1, scopedSearchNanoseconds=4)
                for phase, listings in zip(run.PHASES, (27, 0, 12, 0, 27, 27))
            } for mode, usage in (("full", 100), ("compact", 40))
        }
        for phase in run.CONVERSION:
            self.sample["full"][phase] = self.sample["compact"]["verify"].copy()

    def test_child_failure_is_reported_and_the_disposable_fixture_is_removed(self):
        requests = []

        def timeout(command, **kwargs):
            requests.append(json.loads(kwargs["input"]))
            raise subprocess.TimeoutExpired(command, kwargs["timeout"])

        with mock.patch.object(run.subprocess, "run", side_effect=timeout):
            with self.assertRaisesRegex(RuntimeError, "compact build failed"):
                run.trial("helper", self.workload, "compact")
        self.assertEqual(len(requests), 1)
        self.assertFalse(Path(requests[0]["directory"]).exists())

    def test_restarts_share_one_private_fixture_per_mode_and_never_put_keys_in_arguments(self):
        requests = []

        def measure(command, **kwargs):
            self.assertEqual(command, ["helper"])
            request = json.loads(kwargs["input"])
            root = Path(request["directory"])
            for folder in (root, root / "files", root / "state"):
                self.assertEqual(folder.stat().st_mode & 0o777, 0o700)
            requests.append(request)
            return subprocess.CompletedProcess(command, 0, stdout="{}")

        with mock.patch.object(run.subprocess, "run", side_effect=measure):
            for mode in run.MODES:
                start = len(requests)
                run.trial("helper", self.workload, mode)
                phases = requests[start:]
                self.assertEqual([row["phase"] for row in phases[:len(run.PHASES)]], list(run.PHASES))
                self.assertEqual([row["mode"] for row in phases[:len(run.PHASES)]], [mode] * len(run.PHASES))
                if mode == "full":
                    self.assertEqual([(row["phase"], row["mode"]) for row in phases[len(run.PHASES):]],
                                     [("verify", "compact"), ("verify", "compact")])
                self.assertEqual(len({row["directory"] for row in phases}), 1)
                self.assertEqual(len({row["key"] for row in phases}), 1)
                self.assertFalse(Path(phases[0]["directory"]).exists())
        self.assertEqual(len({row["key"] for row in requests}), len(run.MODES))

    def test_an_existing_report_is_untouched_and_refused_before_any_work(self):
        with tempfile.TemporaryDirectory() as folder:
            report = Path(folder) / "existing.json"
            report.write_bytes(b"keep")
            with mock.patch.object(run.sys, "argv", ["run.py", "--output", str(report)]), \
                    mock.patch.object(run, "build") as build, contextlib.redirect_stderr(io.StringIO()):
                with self.assertRaises(SystemExit) as failure:
                    run.main()
                self.assertEqual(failure.exception.code, 2)
                build.assert_not_called()
            self.assertEqual(report.read_bytes(), b"keep")

    def test_slow_measurements_remain_separate_columns(self):
        self.sample["full"]["build"].update(
            wallNanoseconds=30_000_000_000, lookupP95Nanoseconds=110_000_000,
            searchNanoseconds=5_000_000, searchCpuNanoseconds=9_000_000, projectSearchNanoseconds=123_000,
            projectSearchCpuNanoseconds=121_000, scopedSearchNanoseconds=3_000_000)
        with contextlib.redirect_stdout(io.StringIO()) as table:
            run.summarize([self.sample])
        row = next(line for line in table.getvalue().splitlines() if line.startswith("full"))
        self.assertEqual(row.split()[-7:], ["30000.0", "110000.0", "5.000", "9.000", "0.123", "0.121", "3.000"])

    def test_correct_totals_and_full_reference_with_deletions(self):
        for phase in ("churn", "verify", "refresh", "repair"):
            self.sample["full"][phase].update(records=187, deleted=60)
        for mode, phases in self.sample.items():
            run.check(self.workload, mode, phases)
        run.check_standard([self.sample])

    def test_rejects_leaves_tombstones_rescans_and_missing_counters(self):
        for phase, change in (
                ("build", dict(records=38)),
                ("churn", dict(records=38, deleted=1)),
                ("reopen", dict(listings=1)),
                ("churn", dict(listings=11)),
                ("refresh", dict(listings=28)),
                ("repair", dict(listings=26)),
                ("verify", dict(footprintBytes=0)),
                ("verify", dict(peakBytes=10)),
                ("verify", dict(scopedSearchNanoseconds=None)),
                ("verify", dict(projectSearchNanoseconds=-1)),
                ("verify", dict(searchCpuNanoseconds=None)),
                ("verify", dict(physicalWrites=-1)),
                ("verify", dict(nameBytes=0)),
                ("verify", dict(nameBytes=14)),
                ("verify", dict(storeBytes=0))):
            with self.subTest(phase=phase, change=change):
                phases = copy.deepcopy(self.sample["compact"])
                phases[phase].update(change)
                with self.assertRaises(RuntimeError):
                    run.check(self.workload, "compact", phases)

    def test_conversion_requires_no_scan_or_deleted_file_records(self):
        for phase in run.CONVERSION:
            for change in (dict(deleted=1, records=38), dict(listings=1), dict(records=127)):
                with self.subTest(phase=phase, change=change):
                    phases = copy.deepcopy(self.sample["full"])
                    phases[phase].update(change)
                    with self.assertRaises(RuntimeError):
                        run.check(self.workload, "full", phases)

    def test_memory_and_storage_must_both_improve_before_and_after_edits(self):
        for phase in ("reopen", "verify", "refresh", "repair"):
            for key in ("footprintBytes", "storeBytes"):
                with self.subTest(phase=phase, key=key):
                    bad = copy.deepcopy(self.sample)
                    bad["compact"][phase][key] = bad["full"][phase][key]
                    run.check_standard([bad, self.sample, self.sample])
                    with self.assertRaises(RuntimeError):
                        run.check_standard([bad, self.sample, bad])


BINARY = os.environ.get("STRATA_INDEX_MEMORY_BENCH")


@unittest.skipUnless(BINARY, "Set STRATA_INDEX_MEMORY_BENCH to test the built executable")
class IndexMemoryExecutableTests(unittest.TestCase):
    def assert_refused(self, data):
        child = subprocess.run([BINARY], input=data, text=True, capture_output=True, timeout=60)
        self.assertEqual(child.returncode, 1, child.stderr)
        self.assertIn("Index memory benchmark failed", child.stderr)
        self.assertEqual(child.stdout, "")

    def test_bad_requests_exit_cleanly(self):
        for data in ("", "{", "{}"):
            with self.subTest(data=data):
                self.assert_refused(data)

    def test_invalid_fixtures_are_refused_before_any_files_are_created(self):
        with tempfile.TemporaryDirectory(prefix="strata-index-memory-") as directory:
            root = Path(directory).resolve()
            for folder in ("files", "state", "target"):
                (root / folder).mkdir(mode=0o700)
            request = dict(run.STANDARD, directory=str(root), phase="build", mode="compact", events="files", uniqueSources=False,
                           key=base64.b64encode(secrets.token_bytes(32)).decode("ascii"))
            for change in (dict(files=2**63 - 1), dict(projects=256, folders=512, files=8192),
                           dict(rounds=-1), dict(key=""), dict(directory=str(root / "target"))):
                with self.subTest(change=change):
                    self.assert_refused(json.dumps(dict(request, **change)))

            state = root / "state"
            state.chmod(0o755)
            self.assert_refused(json.dumps(request))
            self.assertEqual(list(state.iterdir()), [])
            state.rmdir()
            state.symlink_to(root / "target", target_is_directory=True)
            self.assert_refused(json.dumps(request))
            self.assertEqual(list((root / "target").iterdir()), [])
            self.assertEqual(list((root / "files").iterdir()), [])

    def test_overflow_releases_only_excess_trees_before_quiet(self):
        # 258 independent trees, two beyond the worker's waiting budget.
        workload = dict(projects=86, sources=4, folders=2, files=4, rounds=2, events="files", uniqueSources=True)
        for mode in run.MODES:
            with self.subTest(mode=mode):
                run.check(workload, mode, run.trial(BINARY, workload, mode))


if __name__ == "__main__":
    unittest.main()
