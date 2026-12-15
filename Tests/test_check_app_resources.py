import contextlib
import importlib.util
import io
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import Mock


SCRIPT = Path(__file__).resolve().parents[1] / "scripts/check-app-resources.py"
spec = importlib.util.spec_from_file_location("check_app_resources", SCRIPT)
resources = importlib.util.module_from_spec(spec)
spec.loader.exec_module(resources)


class ResourceCheckTests(unittest.TestCase):
    def run_probe(self, probe, run):
        errors = io.StringIO()
        with tempfile.TemporaryDirectory() as root, contextlib.redirect_stderr(errors):
            status = resources.main([Path(root) / "Host.app", probe, Path(root) / "sample.md"], run)
        return status, errors.getvalue()

    def test_expired_process_fails_once_and_cleans_up_its_host(self):
        def expire(command, *, timeout, **options):
            self.assertTrue(Path(command[0]).is_file())
            raise subprocess.TimeoutExpired(command, timeout)

        run = Mock(side_effect=expire)
        status, diagnostic = self.run_probe(SCRIPT, run)
        run.assert_called_once()
        self.assertEqual(status, 124)
        self.assertIn("timed out", diagnostic)
        self.assertFalse(Path(run.call_args.kwargs["cwd"]).exists())

    def test_missing_probe_is_a_setup_error(self):
        run = Mock()
        with tempfile.TemporaryDirectory() as root:
            status, diagnostic = self.run_probe(Path(root) / "missing-probe", run)
        run.assert_not_called()
        self.assertEqual(status, 1)
        self.assertIn("missing-probe", diagnostic)
