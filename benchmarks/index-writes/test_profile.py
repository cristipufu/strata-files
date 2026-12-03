import io
import json
from contextlib import redirect_stdout
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from accounting import inspect_interval
from report import compare, p95
from run import delta, publish
from sustained import measure
from workload import OPERATIONS, Payload, Workload, inspect


class IndexProfileTests(unittest.TestCase):
    def exercise(self, operation):
        with tempfile.TemporaryDirectory() as temp:
            files = Path(temp) / "files"
            files.mkdir()
            work = Workload(files, operation, rounds=2, batch=2, payloads=[Payload(0, 257), Payload(1, 257)],
                            sync=False, tree_files=3)
            work.seed()
            for step in (0, 1):
                pairs = work.plan(step)
                paths = work.observed_paths(pairs)
                before = inspect(paths, work.hash_content)
                content, folders = work.perform(pairs, step)
                after = inspect(paths, work.hash_content)
                observed = work.verify_step(before, after, content)
                if operation == "tree-move":
                    self.assertEqual(observed, {"move": 8})
                    self.assertEqual(folders, ["left"])
                if operation in ("idle", "unchanged-event"):
                    self.assertEqual(observed, {})
                    self.assertEqual(folders, [] if operation == "idle" else ["left"])
                if operation in ("rename", "move", "delete", "tree-move", "touch"):
                    self.assertEqual(content, 0)
                if operation == "atomic-save":
                    self.assertTrue(all(before[p].identity != after[p].identity for p in paths))

    def test_every_operation_matches_observed_file_changes_in_both_directions(self):
        for op in OPERATIONS:
            with self.subTest(operation=op):
                self.exercise(op)

    def test_large_payload_streams_the_exact_length_and_repeats_identically(self):
        payload = Payload(3, 2 * Payload.block_size + 17)
        a, b = io.BytesIO(), io.BytesIO()
        self.assertEqual(payload.write(a), payload.size)
        payload.write(b)
        self.assertEqual(a.getvalue(), b.getvalue())
        self.assertNotEqual(a.getvalue()[:Payload.block_size], a.getvalue()[Payload.block_size:2 * Payload.block_size])

    def test_mismatched_comparisons_and_counter_resets_are_rejected(self):
        with self.assertRaises(ValueError):
            compare({"schema": 1, "workload": {"batch": 1}}, {"schema": 1, "workload": {"batch": 2}})
        with self.assertRaises(RuntimeError):
            delta({"physicalBytes": 100}, {"physicalBytes": 10})
        self.assertEqual(p95(range(1, 21)), 19)

    def test_publishing_a_new_report_preserves_an_existing_one(self):
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / "report.json"
            publish(path, {"first": True})
            before = path.read_bytes()
            with self.assertRaises(FileExistsError):
                publish(path, {"second": True})
            self.assertEqual(path.read_bytes(), before)

    def test_sustained_budget_failure_preserves_the_measurement_after_recovery(self):
        ran = []
        def replay(args, timeout):
            ran.append(args[1])
            self.assertTrue(Path(args[2]).is_dir())
            self.assertEqual(args[3], "960")
            return subprocess.CompletedProcess(args, 2 if args[1] == "--sustained-reopen" else 0,
                                               stdout=json.dumps({"checkpoints": 960, "samples": [], "physicalBytes": 1,
                                                                  "physicalLimitBytes": 1, "logicalBytes": 0, "logicalLimitBytes": 1}).encode())
        stub_trace = {"findings": [], "total": {"index": {"physicalBytes": 1}}}
        with patch("sustained.run_stage", side_effect=replay), patch("sustained.sustained_intervals", return_value=stub_trace):
            result = measure(Path("unused"), 960, 60)
        self.assertEqual(ran, ["--sustained-seed", "--sustained-writer", "--sustained-reopen"])
        self.assertTrue(result["recovered"])
        self.assertFalse(result["withinBudget"])

    def test_a_recovery_failure_cannot_be_reported_as_a_budget_result(self):
        ok = subprocess.CompletedProcess([], 0)
        failed = subprocess.CompletedProcess([], 1)
        with patch("sustained.run_stage", side_effect=[ok, ok, failed]):
            with self.assertRaises(subprocess.CalledProcessError):
                measure(Path("unused"), 960, 60)

    def test_accounting_rejects_unclassified_writes_and_physical_residuals_independently(self):
        transactions = dict(metadataBytes=0, editCheckpointBytes=100, baseCheckpointBytes=0, foldBytes=0,
                            rollbackBytes=0, schemaBytes=0, unclassifiedBytes=0)
        scope = {"index": {"physicalBytes": 200}, "sqlTransactions": transactions,
                 "physicalDuringTransactions": dict(transactions, editCheckpointBytes=200),
                 "sqlite": {"databaseBytes": 60, "journalBytes": 40, "otherBytes": 0, "walBytes": 0}}
        def issues():
            return {rule: size for rule, size in inspect_interval(scope, False) if size}
        self.assertEqual(issues(), {})
        self.assertTrue(any(size for _, size in inspect_interval(scope, True)))
        scope["physicalDuringTransactions"]["editCheckpointBytes"] -= 7
        scope["sqlTransactions"].update(editCheckpointBytes=90, unclassifiedBytes=10)
        self.assertEqual(issues(), {"process bytes outside traced SQL transactions": 7,
                                    "unexpected unclassifiedBytes in a successful warm run (SQLCipher)": 10})
        scope["sqlite"]["databaseBytes"] -= 1
        self.assertEqual(issues()["SQLCipher file and transaction totals differ"], -1)

    def test_matched_comparison_fails_a_late_spike_even_when_the_total_stays_equal(self):
        def report(samples):
            trial = {"operation": "rename", "trial": 1,
                     "checkpoints": [{"changes": {"rename": 1}, "operations": 1, "contentBytes": 0,
                                      "index": {"physicalBytes": value}} for value in samples],
                     "fold": {"index": {"physicalBytes": 0}},
                     "total": {"index": {"physicalBytes": sum(samples), "cpuNanoseconds": 0},
                               "writer": {"physicalBytes": 0}, "sqlite": {"databaseBytes": 0, "journalBytes": 0, "walBytes": 0}}}
            return {"schema": 2, "workload": {"rounds": len(samples)}, "trials": [trial], "accounting": {"findings": []},
                    "provenance": {"hardwareModel": "test", "macOS": "test", "machine": "test"}}
        baseline = report([20, 20, 20, 20])
        with redirect_stdout(io.StringIO()):
            self.assertTrue(compare(baseline, baseline, 0))
            self.assertFalse(compare(baseline, report([5, 5, 5, 65]), 0))
