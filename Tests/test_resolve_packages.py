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


def download_error(status, url="https://example.test/asset.zip"):
    return f"error: failed downloading '{url}' which is required by binary target 'Sparkle': badResponseStatusCode({status})\n"


class PackageResolutionTests(unittest.TestCase):
    def resolve(self, *outputs, hosted=False):
        run = Mock(side_effect=[subprocess.CompletedProcess([], 1 if output else 0, output) for output in outputs])
        sleep = Mock()
        with contextlib.redirect_stdout(io.StringIO()):
            status = resolver.resolve("build folder", run, sleep, hosted=hosted)
        for invocation in run.call_args_list:
            self.assertEqual(invocation.args[0], ["swift", "package", "--scratch-path", "build folder",
                                                  "--force-resolved-versions", "resolve"])
        return status, sleep.call_args_list

    def test_expired_download_recovers_in_the_same_workspace(self):
        self.assertEqual(self.resolve(download_error(618) + "error: fatalError\n", ""), (0, [call(5)]))

    def test_hosted_retry_refreshes_the_original_release_asset_even_on_a_second_618(self):
        original = "https://github.com/sparkle-project/Sparkle/releases/download/2.10.0/Sparkle-for-Swift-Package-Manager.zip"
        mirrors = []
        attempts = 0

        def run(command, **options):
            nonlocal attempts
            if "set-mirror" in command:
                self.assertEqual(command[5], original)
                self.assertTrue(options["check"])
                mirrors.append(command[7])
                return subprocess.CompletedProcess(command, 0)
            attempts += 1
            url = mirrors[-1] if mirrors else original
            output = download_error(618, url) + "error: fatalError\n" if attempts <= 2 else ""
            return subprocess.CompletedProcess(command, int(bool(output)), output)

        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(resolver.resolve(".build", run, Mock(), hosted=True), 0)
        self.assertEqual(attempts, 3)
        self.assertEqual(len(set(mirrors)), 2)
        for url in mirrors:
            self.assertEqual(url.split("?")[0], original)
            self.assertRegex(url.split("?")[1], r"^strata_retry=[0-9a-f]{32}$")

    def test_hosted_public_clone_challenge_is_retried_without_credentials(self):
        def failure(repository):
            return (f"error: 'package': Failed to clone repository https://github.com/{repository}:\n"
                    "    fatal: could not read Username for 'https://github.com': terminal prompts disabled\n"
                    "    fatal: expected flush after ref listing\n")
        challenged = failure("sqlcipher/SQLCipher.swift") + failure("sparkle-project/Sparkle") + "error: fatalError\n"
        self.assertEqual(self.resolve(challenged, "", hosted=True), (0, [call(5)]))
        self.assertEqual(self.resolve(challenged, challenged, challenged, hosted=True), (1, [call(5), call(20)]))
        self.assertEqual(self.resolve(challenged), (1, []))
        for permanent in (failure("owner/private"), "error: invalid revision\n", download_error(404)):
            self.assertEqual(self.resolve(challenged + permanent, hosted=True), (1, []))

    def test_persistent_download_failure_stops_after_the_last_attempt(self):
        self.assertEqual(self.resolve(download_error(503), download_error(429), download_error(618)),
                         (1, [call(5), call(20)]))

    def test_permanent_or_mixed_errors_fail_immediately(self):
        checksum = "error: checksum of downloaded artifact does not match checksum specified by the manifest\n"
        for output in (checksum, download_error(404), download_error(618) + checksum + "error: fatalError\n", "error: fatalError\n", "error: invalid manifest\n"):
            with self.subTest(output=output):
                self.assertEqual(self.resolve(output), (1, []))

    def test_success_needs_one_attempt(self):
        self.assertEqual(self.resolve(""), (0, []))
