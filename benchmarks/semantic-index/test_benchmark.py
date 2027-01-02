from contextlib import redirect_stderr, redirect_stdout
import io
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import fixtures
import run


class SemanticBenchmarkTests(unittest.TestCase):
    def test_edit_changes_the_marker_and_stamp_without_changing_size_or_neighbors(self):
        for size in (0, 64, 1870, 24000):
            with self.subTest(size=size), tempfile.TemporaryDirectory() as folder:
                root = Path(folder)
                fixtures.populate(root, 3, size)
                paths = [fixtures.document(root, i) for i in range(3)]
                self.assertEqual(list((root / "documents" / "project").iterdir()), [paths[0]])
                original = [(p.read_bytes(), p.stat().st_mtime_ns) for p in paths]
                self.assertGreater(original[0][1], original[1][1])
                self.assertGreater(original[1][1], original[2][1])
                fixtures.write(root, 1, size, version=1)
                edited = [(p.read_bytes(), p.stat().st_mtime_ns) for p in paths]
                self.assertEqual(original[::2], edited[::2])
                self.assertEqual(len(original[1][0]), len(edited[1][0]))
                self.assertGreater(edited[1][1], original[0][1])
                self.assertTrue(edited[1][0].startswith(fixtures.marker(1, 1).encode()))
                self.assertNotIn(fixtures.marker(1, 0).encode(), edited[1][0])

    def test_invalid_workloads_and_existing_reports_are_rejected_before_launch(self):
        with tempfile.TemporaryDirectory() as folder, patch.object(run, "build") as build:
            report = Path(folder) / "report.json"
            report.write_bytes(b"earlier report")
            for flags in (["--model", "native", "--checkpoint-every", "20"], ["--trials", "0"],
                          ["--documents", "1"], ["--text-bytes", "10"], ["--output", str(report)]):
                with self.subTest(flags=flags), redirect_stderr(io.StringIO()), \
                        patch("sys.argv", ["run.py"] + flags), self.assertRaises(SystemExit) as exit:
                    run.main()
                self.assertEqual(exit.exception.code, 2)
            build.assert_not_called()
            self.assertEqual(report.read_bytes(), b"earlier report")

    def test_catalog_rejects_retained_vectors_and_work_on_unchanged_documents(self):
        clean = dict(wordBytes=0, sentenceBytes=0, physicalBytes=0, sqlite=dict(writeCalls=0), processed=0, indexed=32)
        run.check_catalog("build", clean)
        run.check_unchanged("catalog", clean, 32)
        for key in ("wordBytes", "sentenceBytes"):
            with self.subTest(key=key), self.assertRaisesRegex(RuntimeError, "passage vectors"):
                run.check_catalog("catalog", dict(clean, **{key: 1}))
        for change in (dict(physicalBytes=1), dict(sqlite=dict(writeCalls=1)), dict(processed=1), dict(indexed=31)):
            with self.subTest(change=change), self.assertRaisesRegex(RuntimeError, "changed documents"):
                run.check_unchanged("catalog", dict(clean, **change), 32)

    def test_scoped_search_keeps_only_the_selected_document_warm(self):
        scoped = dict(firstHit=fixtures.name(0), indexed=200, wordBytes=2048, sentenceBytes=0)
        run.check_scope(scoped, dict(wordBytes=131072))
        for change in (dict(firstHit=fixtures.name(1)), dict(wordBytes=0), dict(wordBytes=131072)):
            with self.subTest(change=change), self.assertRaisesRegex(RuntimeError, "Scoped"):
                run.check_scope(dict(scoped, **change), dict(wordBytes=131072))

    def test_all_trials_must_meet_each_limit(self):
        trial = dict(build=dict(physicalBytes=399, storeBytes=100),
                     edit=dict(physicalBytes=262144), delete=dict(physicalBytes=262144))
        run.check_limits([trial])
        for phase in ("build", "edit", "delete"):
            for value in (0, trial[phase]["physicalBytes"] + 1):
                broken = {**trial, phase: dict(trial[phase], physicalBytes=value)}
                with self.subTest(phase=phase, value=value), self.assertRaisesRegex(RuntimeError, phase):
                    run.check_limits([trial, broken, trial])

    def test_a_failed_budget_preserves_the_measurement_and_recovery_evidence(self):
        with tempfile.TemporaryDirectory() as folder:
            report = Path(folder) / "report.json"
            flags = ["run.py", "--trials", "1", "--binary", __file__, "--output", str(report)]
            recovery = dict(afterRollback=dict(indexed=100))
            result = dict(build=dict(physicalBytes=500, storeBytes=100, checkpoints=[20]))
            with patch("sys.argv", flags), patch.object(run, "trial", side_effect=[recovery, result]), \
                    patch.object(run, "summarize"), redirect_stdout(io.StringIO()), self.assertRaises(RuntimeError):
                run.main()
            saved = json.loads(report.read_text(encoding="utf-8"))
            self.assertEqual(saved["trials"], [result])
            self.assertEqual(saved["recovery"], recovery)
