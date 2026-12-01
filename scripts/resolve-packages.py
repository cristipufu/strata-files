#!/usr/bin/env python3
"""Resolve the locked SwiftPM packages before a build or test uses this workspace."""
import argparse
import re
import subprocess
import sys
import time


RETRY_DELAYS = (5, 20)
TRANSIENT_DOWNLOAD = re.compile(r"failed downloading .*badResponseStatusCode\((408|429|500|502|503|504|618)\)")


def transient_download_failure(output):
    errors = [line for line in output.splitlines() if line.startswith("error:")]
    return bool(errors) and all(TRANSIENT_DOWNLOAD.search(error) for error in errors)


def resolve(scratch_path, run=subprocess.run, sleep=time.sleep):
    command = ["swift", "package", "--scratch-path", scratch_path, "--force-resolved-versions", "resolve"]
    for attempt in range(len(RETRY_DELAYS) + 1):
        result = run(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        print(result.stdout, end="", flush=True)
        if result.returncode == 0 or attempt == len(RETRY_DELAYS) or not transient_download_failure(result.stdout):
            return result.returncode
        delay = RETRY_DELAYS[attempt]
        print(f"Package download failed temporarily. Retrying in {delay}s.", flush=True)
        sleep(delay)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--scratch-path", default=".build")
    sys.exit(resolve(parser.parse_args().scratch_path))
