#!/usr/bin/env python3
"""Resolve the locked SwiftPM packages before a build or test uses this workspace."""
import argparse
import os
import re
import subprocess
import sys
import time
from urllib.parse import urlsplit
from uuid import uuid4


RETRY_DELAYS = (5, 20)
TRANSIENT_DOWNLOAD = re.compile(
    r"error: failed downloading '([^']+)' .*badResponseStatusCode\((408|429|500|502|503|504|618)\)$"
)


def retryable_downloads(output):
    # SwiftPM resolve appends a generic footer after the actual diagnostics.
    errors = [line for line in output.splitlines() if line.startswith("error:") and line != "error: fatalError"]
    matches = [TRANSIENT_DOWNLOAD.fullmatch(error) for error in errors]
    return [match.groups() for match in matches] if all(matches) else []


def refresh_expired_links(downloads, run):
    for url, status in downloads:
        parts = urlsplit(url)
        if status != "618" or parts.scheme != "https" or parts.netloc != "github.com" or "/releases/download/" not in parts.path:
            continue
        if parts.query and not re.fullmatch(r"strata_retry=[0-9a-f]{32}", parts.query):
            continue
        original = parts._replace(query="").geturl()
        # The runner can cache an expired redirect. SwiftPM verifies the same manifest checksum at the fresh URL.
        run(["swift", "package", "config", "set-mirror", "--original", original,
             "--mirror", f"{original}?strata_retry={uuid4().hex}"], check=True)


def resolve(scratch_path, run=subprocess.run, sleep=time.sleep, hosted=False):
    command = ["swift", "package", "--scratch-path", scratch_path, "--force-resolved-versions", "resolve"]
    for attempt in range(len(RETRY_DELAYS) + 1):
        result = run(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        print(result.stdout, end="", flush=True)
        if result.returncode == 0 or attempt == len(RETRY_DELAYS):
            return result.returncode
        downloads = retryable_downloads(result.stdout)
        if not downloads:
            return result.returncode
        if hosted:
            refresh_expired_links(downloads, run)
        delay = RETRY_DELAYS[attempt]
        print(f"Package download failed temporarily. Retrying in {delay}s.", flush=True)
        sleep(delay)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--scratch-path", default=".build")
    sys.exit(resolve(parser.parse_args().scratch_path, hosted=os.getenv("RUNNER_ENVIRONMENT") == "github-hosted"))
