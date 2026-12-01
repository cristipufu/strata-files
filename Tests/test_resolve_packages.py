import contextlib
import importlib.util
import io
from pathlib import Path
import subprocess
import unittest
from unittest.mock import Mock, call


SCRIPT = Path(__file__).resolve().parents[1] / "scripts/resolve-packages.py"
spec = importlib.util.spec_from_file_location("resolve_packages", SCRIPT)
resolver = importlib.util.module_from_spec(spec)
spec.loader.exec_module(resolver)


def download_error(status):
    return f"error: failed downloading 'https://example.test/asset.zip' which is required by binary target 'Sparkle': badResponseStatusCode({status})\n"


class PackageResolutionTests(unittest.TestCase):
    def resolve(self, *outputs):
        run = Mock(side_effect=[subprocess.CompletedProcess([], 1 if output else 0, output) for output in outputs])
        sleep = Mock()
        with contextlib.redirect_stdout(io.StringIO()):
            status = resolver.resolve("build folder", run, sleep)
        for invocation in run.call_args_list:
            self.assertEqual(invocation.args[0], ["swift", "package", "--scratch-path", "build folder",
                                                  "--force-resolved-versions", "resolve"])
        return status, sleep.call_args_list

    def test_expired_download_recovers_in_the_same_workspace(self):
        self.assertEqual(self.resolve(download_error(618), ""), (0, [call(5)]))

    def test_persistent_download_failure_stops_after_the_last_attempt(self):
        self.assertEqual(self.resolve(download_error(503), download_error(429), download_error(618)),
                         (1, [call(5), call(20)]))

    def test_permanent_or_mixed_errors_fail_immediately(self):
        checksum = "error: checksum of downloaded artifact does not match checksum specified by the manifest\n"
        for output in (checksum, download_error(404), download_error(618) + checksum, "error: invalid manifest\n"):
            with self.subTest(output=output):
                self.assertEqual(self.resolve(output), (1, []))

    def test_success_needs_one_attempt(self):
        self.assertEqual(self.resolve(""), (0, []))
